# Roadmap

AI Studio is built so that it is useful as early as possible: after stage 3 it replaces a chat app, after stage 4 it replaces Siri+, after stage 5 it works on its own. Durations are rough, for full-time work.

Design mockups: <https://claude.ai/artifact/Accgsm8K5vaS3uxnehQQjd>

## Architecture in one picture

```
 Sensors / triggers                  Surfaces (UI)
 call audio, git, calendar,          main window: projects, chat,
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
| Project | One or more repositories (folders on this Mac or git repositories, the first being the main one) and the one environment they share: instructions (`AGENTS.md`), agents, MCP tools, memory. |
| Task | A unit of work in a project: title, description, status (queued → running → waiting for you → review → done), and its context — the conversation, notes, files touched, diff and which agent did what. Any task can be given to any of the project's agents; when one is done, the task with its whole context passes to the next (`@dev` → `@review` → back), as in Orca. Created by the user or by a task-source MCP server. Runs in the project's environment. |
| Task source | An MCP server that creates and updates tasks on its own — from GitHub issues, Linear, Jira, failing CI, review comments… AI Studio ships a set of them; a project turns on the ones it wants. |
| Environment | Where a project's files live and its commands run, chosen per project: **local** (a folder on this Mac), **SSH** (a folder on a remote machine) or **sandbox** (a container with a private clone: Docker now, Apple Containerization later). Tools (files, shell, git) go through it. |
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
- [x] App shell: Dock app, menu bar item, main window with sections (the ⌃⌥Space panel was removed: the project chat replaced it)
- [x] Build and signing scripts, CI
- [ ] CI green on GitHub

**Done when** the empty app builds in CI and runs from the Dock.

## Stage 1 — Agent core (1.5–2 weeks) — in progress

- [x] `Providers` module: tool calling for the Anthropic API and OpenAI-compatible servers (OpenAI, DeepSeek, Ollama, LM Studio, OpenRouter).
- [ ] ChatGPT and Claude Code subscriptions (ported from Siri+).
- [x] Permission UI: allow once, allow for the whole agent (revocable in Settings), or deny; the shell and screenshots ask every time.
- [x] Built-in tools: files (read, Spotlight search), shell (always asks), clipboard, screenshot with text recognition, open app or link.
- [x] `Store` module: sessions in SQLite (GRDB) — chats outside projects (`chat`, `chatTurn`), picked up after a relaunch.
- [x] The agent runs in the chat: streamed text, tool steps, approvals. Provider, model and key in Settings (key in the keychain).

**Done when** the agent reads a file, runs `git log` after approval and answers a question about the code.

## Stage 2 — MCP (1 week)

- `MCPKit` on the official MCP Swift SDK: stdio and Streamable HTTP.
- Tools screen: add, disable, trust level per tool.
- Servers per project, configured as in VS Code (stdio, HTTP, SSE) and importable from VS Code's `mcp.json` and the project's `.mcp.json` / `.vscode/mcp.json` — configs done, connecting arrives here.
- A catalog of ready-made servers (`MCPCatalog`): GitHub (hosted), GitLab (`mcp-remote` to `/api/v4/mcp`), Atlassian (our `atlassian-mcp`), Kafka (`mcp-confluent`), MongoDB, PostgreSQL / MySQL / SQL Server (MCP Toolbox), ClickHouse, Redis, S3 (AWS API server) — done.
- `MCPKit` on the MCP Swift SDK: start stdio servers with the tools' PATH (npx, uv, uvx), connect HTTP ones, list their tools as AgentKit tools — risk from the tool's annotations (`readOnlyHint` → read, `openWorldHint: false` → write, else external) — and give agents the project's servers; a server that exits fails at once with its stderr; status and Reconnect on the project page — done. Checked against atlassian-mcp (43 tools).
- Secrets (tokens, passwords and connection strings in env and headers) live in the Keychain; the project keeps references, filled in only when a server starts; old projects' secrets moved once at launch — done (`Secrets`, `MCPSecrets`).

**Done when** the GitHub and filesystem servers work and the agent picks their tools on its own.

## The working model

This is how AI Studio is used, and every screen serves it:

1. **Project** — one or more repositories with their settings: environment (this Mac, SSH, Docker Sandbox), agents, MCP servers.
2. **Tasks** — the project's list of work. The user writes them, or task-source MCP servers create them (an issue was opened, CI failed).
3. **Dialog** — pick any task and give it to an agent; the agent works in the task's conversation, asking before risky steps.
4. **Hand-off** — when the agent is done, its context (conversation, notes, diff) passes with the task to another agent, and so on: `@dev` writes, `@review` checks, `@dev` fixes, the user accepts. As in Orca.
5. **`@lead`** can do the picking and handing off itself; the user steps in only for decisions.

## Stage 3 — Interface v1 (1.5–2 weeks)

- Project page laid out like Orca: the chat with the project's agents in the middle (agent picker, dictation toggled by Fn — done), the project's files on the right, one root per repository; files open as tabs beside the task in CodeEdit's source editor (editing, ⌘S, highlighting for its languages, folding, minimap, find and replace) in the JetBrains colours; the split and the panel's visibility are remembered — done; a Changes panel lists each repository's changed files (git status on the project's host, read again after every agent turn) and opens a file's diff against HEAD in a preview tab, numbered and coloured — done. Files and diffs open in ai-editor (Gram) through its `gram://file` and `gram://ssh` links, at the debugger's stop or the first changed line; not for sandboxes — done, not yet tried with Gram installed. Sidebar: Inbox (everything waiting for the user, across projects) · Projects, each opening into its tasks with their status · Chats (without a project) · Automations / Agents · Tools · Memory. Sections that are not ready stay hidden.
- Projects and tasks: a New Project window — source (a folder on this Mac or a git repository, cloned for local projects), then environment (this Mac, SSH host from `~/.ssh/config`, Docker sandbox), agents and MCP servers (stdio, HTTP or SSE, added by hand or imported from VS Code and the project's configs); projects can be edited later — done, kept in SQLite (`Store`); a project page with tasks by status, its agents and spend; a task page is the chat with the diff. Tasks are created by the user, by `@lead` from one goal, or by task-source MCP servers.
- Tasks in `Store` (title, description, status, source, history); give a task to an agent from the dialog; hand it to another agent with a note — the next agent gets a briefing of everything done on it; the task's history shows who did what; statuses follow the agent (running, waiting for you, review) — done.
- `@lead`, the orchestrator: given a task as a goal, it splits it into tasks (`create_task`), gives them to agents (`hand_off`), gets each agent's result back as a report, hands on or closes (`set_status`), and asks the user only for decisions; its tools are `write`, so the permission gate covers them ("Allow for @lead" once); it stops for the user after 20 reports per goal; the sidebar shows a goal's tasks under it — done (`Orchestration`).
- Agent profiles (`@default`, `@dev`); per-agent provider and model, so one chat can mix a strong coder and a cheap reviewer — done (on each agent's card on the Agents page; an agent without its own uses the one from Settings → Model).
- Project teams — done (Edit Project → Team; templates One Agent, Coordinator + Planner + Reviewer, Ladder; per-agent provider and model, tools all / read-only / none, price tier, when to call; only the coordinator consults, a teammate gets the task's condensed briefing, a paid call needs the user's yes and stays within its daily limit; Gemini added as a provider). Spend: every model turn's tokens (OpenAI-compatible servers via `stream_options.include_usage`, Anthropic from `message_start`/`message_delta`) kept per agent, model, task and chat; the task header shows its tokens and cost, the project panel this month's spend by agent; dollars where an agent has prices. Not yet: a live run with real models. Plan as written: each project defines its agents — handle, role, provider and model, tools (all, read-only, none), when to call it, price tier (free, cheap, paid), limits — with exactly one coordinator that holds the task's conversation and calls the others through `ask_agent` / `hand_off` with their descriptions and a condensed context (the task's briefing, not the whole conversation). A paid specialist is the last resort: called only when the coordinator is stuck, each call approved with its estimated cost, a daily limit. Team templates (one agent; coordinator + planner + reviewer; a ladder of planner, architect, paid specialist and free workers); the built-in agents become the default template. Gemini (OpenAI-compatible) and the ChatGPT subscription as providers; spend per agent and task. Edit Project → Team.
- Several agents in one chat: every entry knows which agent wrote it (others' replies reach the model marked as theirs); `@name` hands the chat to another agent; a `handoff` tool lets an agent pass it on itself; an `ask_agent` tool delegates a task and returns only the result. Done: `@name` at the start of a message gives the chat or task to that agent; the next agent is told the earlier answers were another's; `ask_agent` runs another built-in agent (not `@lead`, not external ones) on its own model with the same tools and permission gate, and returns its answer. `hand_off` lets an agent pass the conversation on when its answer ends (in a task, recorded in its history), three in a row at most until the user writes — done.
- Code in chats: read-only view and side-by-side diff with syntax highlighting (tree-sitter) — done: the diff is unified or in two columns, both files coloured by tree-sitter in the editor's theme; accept, reject, or send back to the agent with a note — accept (into the index), reject (back to HEAD, asked first) and send back (a note about the file to the task's agent) done on the Changes panel's diff; "Open in editor" (Zed, VS Code, Xcode, JetBrains) at the right line.
- Final icon: a lunar halo (see mockups) with all macOS 26 appearances; a flat version for 16–32 px; menu bar glyph; "hide from Dock" option — done (Settings → Appearance; AI Studio becomes an accessory app in the menu bar).
- Icon picker in Settings → Appearance: alternate halo icons applied with `NSApp.applicationIconImage` (Dock while running — done, `AppIconChoice`) and `NSWorkspace.setIcon` (Finder, Dock when closed), reapplied after updates. Alternates are static images, so only the default icon follows dark, clear and tinted modes. Check first that `setIcon` keeps microphone and screen-recording permissions; if not, use a Dock tile plugin.
- English and Russian string catalogs.
- [x] Redesign of layout, icons and UX (done 2026-11-30, checked in both themes and in Russian): a real window toolbar instead of the empty title strip over the tabs, run and debug as one grouped control; task header actions (hand off, done, open the issue or PR) as icon buttons; the diff's five text buttons as an icon group with Accept as the main action; tidy project-panel cards (no truncated buttons or doubled labels); the Changes panel with file icons, accepted/not accepted groups and a filter; sidebar "+" buttons on group headers, agent avatars on tasks, chats by date, a live "who works on what" card; Inbox grouped with actions in its cards; Edit Project split into sections; one SF Symbols set for every action, source kind, file type, status and agent; a ⌘K command palette, shortcuts for hand off / done / accept, context menus on every row, drag between statuses; checked in both themes and in Russian.

**Done when** AI Studio replaces Claude Desktop / ChatGPT for daily use.

## Stage 3.2 — Task sources (1 week)

- AI Studio's own set of task-source MCP servers: GitHub issues and pull-request reviews, Linear, Jira, failing CI. Each exposes tools to list, create and update tasks; AI Studio polls or subscribes and keeps the project's task list in step.
- A project turns sources on in its settings, with filters (labels, assignee) and whether new tasks go straight to an agent or wait for the user.

**Done when** a new GitHub issue with a chosen label shows up as a task in its project and can be handed to `@dev` in one click.

Planned, not started — finishing a task outward:
- Commit, push and pull request when a task is done (a project setting, off by default): a branch per task, a commit of the accepted (staged) changes with a message from the task, push, and a GitHub pull request whose description comes from the task's history (who did what, `Closes #12`). Each step goes through the gate as `external`; in a sandbox the changes are pulled out first. The pull request's link goes into the task's history, and the pull-requests source follows it from there.
- Writing back to the tracker (a source setting): a comment on the issue (GitHub, Linear, Jira) with the task's outcome and the pull request's link; closing the issue or moving the Linear/Jira status when the task is done, reopening when it goes back to work. Through the gate, with the source's credentials (GitHub's token then needs write access to issues); an `ItemWriter` beside `ItemReader` in `TaskSources`.
- Two-way sync with the tracker (a source setting, off by default) — done: a task's status moves its item (Linear/Jira states by a per-status name or picked by name; GitHub/GitLab close and reopen), recorded in the history; the item's comments (GitHub, GitLab without system notes, Linear, Jira over REST or atlassian-mcp) come into the task's history and briefing once each, AI Studio's own reports left out; agents' answers still go only through Report to the Tracker. "Create in Tracker" makes an item for a task of AI Studio's own — GitHub sub-issues and Linear sub-issues under the parent's item, a Jira sub-task, a GitLab issue that names its parent — and ties the task to it. Checked on stand-in servers, not yet against the real trackers.

- GitHub issues — done, built in rather than as an MCP server: module `TaskSources` reads a repository's open issues over the REST API (token in the keychain, Settings → GitHub; public repositories work without), filtered by labels and assignee; `TaskStore.sync` makes new open issues tasks, updates edited ones, closes the tasks of closed or deleted issues and requeues reopened ones (an issue whose label was taken off is left alone). A project's sources are set in Edit Project; they are read every five minutes while the project is open and on "Check Now" on the project page. The first read of a source only queues its issues; later, new ones go to the source's agent if it has one, five per read at most. Tasks show `#12` in the sidebar and link to the issue. Checked against the real API. Pull requests waiting for review (not approved, no drafts) or for the changes reviewers asked (their reviews and line comments in the task), failing GitHub Actions workflows (a task per workflow on a branch, done when it passes again, Dependabot's runs left out), Linear issues of a team (GraphQL, API key) and Jira issues of a JQL query (REST v3, email and API token per site) — done, through one `ItemReader` sync; GitHub's queries checked against the real API, Linear and Jira on stand-in servers.

## Stage 3.5 — Project environments (2 weeks)

One environment per project; files, shell and git tools run through it, so agents work the same way everywhere.

- **Local:** the folder on this Mac, as today. Writes and shell go through the permission gate.
- **SSH:** a folder on a remote machine (host from `~/.ssh/config`, keys stay in the SSH agent). Files and commands run over one kept-alive connection; long runs survive AI Studio closing.
- **Docker Sandbox** (`sbx`, Docker Sandboxes): a microVM per project made with `sbx create --clone` — a private in-sandbox clone of the project, not a mount; agents' commits come back through the `sandbox-<name>` git remote. Daemon check and start, create, start, stop and remove from the project page — done (`Environments`). Before: a container with a private clone of the project, not a mount; ideas from herdr-kit, not integrated with it. Shell inside can be allowed for an agent as a whole, since it changes only the copy; changes reach the Mac only through an approved "take changes" step that shows the diff. Image detected from the project (`go.mod` → Go) or set by its Dockerfile. Runs through the `docker` CLI; no Docker SDK dependency.
- Secrets stay on the Mac (keychain) and are handed in per run; network for the sandbox by an allowlist. Debugging inside a sandbox — done with AI Studio's own sbx kits (`kits/`, carried in the app by `scripts/embed-kits.py`): go (Go, Delve), python (debugpy), node (Node, js-debug), dotnet (.NET SDK, netcoredbg checked against its SHA-256), native (clang, GDB, LLDB, built on plain Debian 13 since the sandbox's hardened mirror lacks clang's dependencies), rust (with native), flutter (the stable SDK cloned for the sandbox's architecture, as Flutter's Linux downloads are x86-64 only; Dart programs and Flutter tests, there being no device). A sandbox gets the kits its project's files call for when it is made; sbx builds them once in its builder sandbox (sbx runs without `docker` on its PATH, or it would want Docker Desktop). Native programs on Linux debug under `gdb -i dap`: LLDB's server crashes in the VM of an M4, whose SME registers the VM advertises but won't give, and GDB's Registers scope fails for the same reason, so registers open only when asked. Commands started in a sandbox use `exec -i`: a `-t` exec without a terminal holds its output and gives up after 30 s in sbx 0.54. Checked live: Go, Python, TypeScript, C#, C++, Rust, Dart and a Flutter test stopped at a breakpoint with the right locals in one sandbox (`LiveKitDebugTests`), and a project's sandbox made by AI Studio with its kits (`STUDIO_KIT_CREATE`). Not yet: a Swift kit; publishing the kits to a registry (sbx accepts only docker.io and dhi.io by default). Network — done through sbx's policy (`SandboxNetwork`): the sandbox's requests as sbx's proxy logged them (allowed and blocked, with counts and the reason), live in "Sandbox Network" from the project page; its own allow and block rules to add and remove (a request's row allows or blocks its host), sbx's rules for every sandbox shown read-only; blocked requests waiting for an answer show over the project with Allow (a rule for this sandbox) and Dismiss. Checked against sbx 0.54 on a throwaway sandbox.
- Parallel tasks in one project: each on its own git worktree inside the environment.
- Apple Containerization as a second sandbox backend once it matures: same OCI images, a container per lightweight VM, a native Swift API.
- **Apple tools over MCP:** containers run Linux, so Xcode, the iOS simulator and devices stay on a Mac. An MCP server on the Mac (this one, or the remote Mac of an SSH project) gives agents in any environment `xcode_build`, `xcode_test`, `simulator_run`, `device_install`, `device_logs` and debugging. It builds the task's current copy in its own worktree on the Mac, with its own DerivedData and a cloned simulator per task. Agents drive the simulator themselves: launch, tap, type, swipe, read the accessibility tree, take screenshots and video; the task page shows the simulator live (ScreenCaptureKit) so the user can watch and take over. Android emulators run on the Mac too; a sandbox reaches them over `adb` through `host.docker.internal`. Build scripts run on the Mac, so every call goes through the permission gate. Use an existing Xcode MCP server if one fits; otherwise write ours.

**Done when** the same task runs on a local, an SSH and a Docker project, sandbox changes come back through "take changes", and an agent in a sandbox builds and runs an iOS app on the simulator through the Mac's MCP server.

- **Hosts** (`ProjectHost`): this Mac, an SSH host (the system's `ssh`, one shared ControlMaster connection; host, port, user and a password from the keychain, a key file, or the SSH agent and `~/.ssh/config`; a new host's key accepted the first time; repositories cloned on the host or pushed there from the Mac with git) and a Docker Sandbox (`sbx exec`). Agents' `read_file`, `list_files`, `write_file`, `edit_file` and `shell` work on the project's host under the same names; the shell asks every time locally and over SSH, and may be allowed for an agent in a sandbox. The file tree and the editor read and save through the host — done. To check on a real SSH host and sandbox: the sandbox's workspace paths are assumed to be the Mac's.

## Stage 3.7 — Run and debug (2–3 weeks)

- Run configurations: VS Code's `tasks.json` and `launch.json`, Makefile targets, `package.json` scripts, `cargo`/`go`/`dotnet`/`flutter` defaults; output in a run panel, on the project's host.
- Debugging over the Debug Adapter Protocol: breakpoints in the editor's gutter, threads, call stack, variables, watch, debug console, stepping. Adapters: `lldb-dap` (C, C++, Rust, Swift), Delve (Go), debugpy (Python), vscode-js-debug (TypeScript, JavaScript), netcoredbg (C#), `flutter debug_adapter` (Dart/Flutter).
- Remote debugging: the adapter runs on the SSH host or in the sandbox and speaks DAP over the same channel as the tools; `attach` to a running process or a port.
- Agents can run configurations and read their output, and set or read breakpoints through tools.

**Done when** a Go service on an SSH host and a Rust binary in a sandbox stop at a breakpoint set in AI Studio.

- **Run configurations** (`Running`): found on the project's host in `.vscode/tasks.json` (shell and process tasks, `cwd`, `env`, `dependsOn`, `osx` overrides, `${workspaceFolder}` and `${env:…}`), Makefile targets, `package.json` scripts (npm, pnpm, yarn or bun by lock file), and the usual `go`/`cargo`/`flutter`/`dart`/`dotnet`/`swift`/`pytest` commands next to their project files, four folders deep. Run from the top bar (⌘R, ⌘. to stop); output streams into a bottom panel with a tab per run. Stopping ends what the command started: its process group on this Mac, a hang-up of its terminal over SSH (`ssh -tt`) and in a sandbox (`sbx exec -t`) — done; checked on t.project and over SSH; in a sandbox too. Tool folders per user (`~/go/bin` and the like) are on the PATH here and on remote hosts.
- **Debugging** (`Debugging`): a DAP client over an adapter's stdio or TCP; `.vscode/launch.json` configurations and compounds with `preLaunchTask`; adapters `dlv dap` (Go), debugpy, `lldb-dap`, the Dart/Flutter adapters and netcoredbg, started on the project's host — on an SSH host or in a sandbox the adapter runs there, and a port is reached through a relay on the host (not `ssh -W`, which servers often forbid). Breakpoints in the editor's gutter (kept per project), the stop as an arrow and a highlighted line, threads, call stack, lazily opened variables, a console that evaluates, F7/F8/⇧F8/F9 stepping. Run, Debug and Profile marks at entry points: Go `main`, tests and benchmarks (profile through `-cpuprofile` and `pprof -top`), Python `__main__` (in the nearest `.venv`/`venv`), Rust `main` (`--bin`/`--example` by the file's place, `async fn main`) and tests (by name, `--test` for `tests/`), C, C++ and Objective-C `main` with their own compiler, Makefile targets (`Makefile`, `GNUmakefile`, `*.mk`, run as `make -f <file> <target>`), Dart and Flutter `main` and `test`/`testWidgets`/`group` by description (from the package root; Flutter's commands when the pubspec depends on the Flutter SDK, the desktop as the device where the app has it; Release as `--release`/`dart compile exe`, Profile as Flutter's profile mode or `dart run --observe`; Debug through `flutter`/`dart debug_adapter`, `--test` for tests) — done; make, C, C++, Objective-C, Python, Rust (cargo), Dart and Flutter, and debugging a Dart main and a Flutter test, checked against the real tools. Homebrew's rustup keg and the usual Flutter folders (`~/flutter`, `~/development/flutter`, fvm) are on the tool PATH. Files in the tree, tabs and Changes show JetBrains-style icons: a language's coloured badge, or a coloured symbol by name (`Makefile`, `Dockerfile`, `go.mod`, `package.json`…) and kind — done, checked in both themes. Checked live: a Go program stops on this Mac and on an SSH host; a Go service in a container on the SSH host, under headless dlv as t.project runs its services, is joined with `mode: remote` and `substitutePath`, stops, and keeps running after the debugger leaves; Python stops in a Docker Sandbox, launched and attached through the relay. Stopping a run in a sandbox signals its process group inside (ending `sbx exec` alone leaves it running). Agents run configurations through `list_run_configurations`, `run_configuration` (waits a while, a server keeps going), `read_run_output` and `stop_run`; their runs show in the panel, and each asks the user except in a sandbox — done. Agents debug through `list_debug_configurations`, `set_breakpoint`, `start_debugging` (a launch.json configuration, or a Go or Python file's main or test), `debug_state` (where it stopped, the stack, the top frame's variables, the console's end), `debug_step`, `debug_evaluate` and `stop_debugging`; each waits for the next stop, the session shows in the panel and the breakpoints in the editor; starting asks the user except in a sandbox — done, checked live with Delve. JavaScript and TypeScript through js-debug (Node, Chrome, Edge; `node`/`chrome` names mapped to its own): a pinned release fetched into the host's cache the first time, its child sessions (`startDebugging`) opened on a second connection and taking over the program's requests; a `.js`/`.ts` file debugs without launch.json; `debugServer` joins a running adapter — done, checked on a stand-in server; not yet on the real js-debug. Breakpoints beyond a line — done: a condition, a hit count or a log message (a logpoint) from a right-click on the dot, drawn as a dot with a bar, a diamond, or a ring when turned off; kept per project, sent only where the adapter says it takes them; agents' `set_breakpoint` takes `condition` and `log_message`. Stopping on exceptions from the filters the adapter offers (raised, uncaught…), kept per project and adapter type; watched expressions evaluated at each stop; a variable's value changed while paused. Checked live under debugpy: a condition stopping at the third pass, a logpoint printing without stopping, a changed value counted on, a caught exception stopping (`conditionsLogpointsValuesAndExceptions`). Debug from the editor for every language it runs — done, each checked live on this Mac's tools (`LiveEditorDebugTests`): Python under the project's `.venv` (debugpy installed once into `~/.cache/ai-studio/debugpy` where it lacks one) and pytest tests (`file::Class::test`, Run and Debug); C, C++ and Objective-C built with `-g -O0` first; Rust mains and tests built by cargo, the binary of that very file found in cargo's JSON, with Rust's LLDB formatters loaded from the toolchain; Swift `@main` and `main.swift` (SwiftPM's product, or a lone file through swiftc) and XCTest/Swift Testing tests to run; JavaScript and TypeScript files under Node and the real js-debug. A configuration can build before its adapter starts (`prepare`), its output in the console, a failure stopping the session. Flutter devices — done: a device menu over a Flutter app's file (Flutter's devices; iOS simulators and Android emulators to start, picked once booted; automatic stays the desktop or Chrome), which Run, Release, Profile and Debug go to — Debug always names one, as Flutter's adapter refuses to pick among several; hot reload and hot restart in the debugger (⌥⌘R, ⇧⌥⌘R) and on saving a Dart file (`flutter.hotReloadOnSave`); DevTools for the running program in the browser (`dart devtools` on its VM service); the app's iOS and macOS projects in Xcode and its Android project in Android Studio. Checked live: a Flutter macOS app debugged, hot reloaded and restarted (`FlutterAppDebugTests`, `STUDIO_FLUTTER_APP=1`).

## Stage 3.8 — External agents (1–2 weeks)

- Coding agents that speak the Agent Client Protocol (v1) — Claude Agent, Codex, Gemini CLI, GitHub Copilot, Qwen Code, OpenCode, goose, Kiro — from the ACP Registry, installed on the project's host (npx, uvx or a checked binary), logged in through their own auth methods or an API key from the keychain, and given tasks like `@dev`: a task passes to or from them with its context.
- Their file reads and writes and their terminals go through the project's host; what they ask to do goes through the permission gate.
- **Core** (`AgentClients`): the JSON-RPC connection, sessions with files, terminals and permission through the host, the registry's catalog with install and start commands per platform — done, checked against a fake agent. **App:** the Agents page lists added agents with their API key (keychain) and a Check that installs and starts one here and shows its log-in methods; the catalog comes live from the registry (the coding agents first, a search); an added agent is a project's `@claude`, `@codex`… and takes tasks: installed and started on the project's host at its first turn, its session kept between turns, a fresh one with the task's briefing on a hand-off, its requests to act in the approval bar ("for this agent" picks its always-allow) — done. **Command-line agents** (`CLIAgent`): Claude Code (`claude -p`, stream-json both ways, one process for the conversation) and Codex (`codex exec --json`, later turns resume the thread) need no adapter and nothing installed: in a Docker Sandbox project each has its own sandbox of its sbx kit (`claude`, `codex`) over the same repositories and acts freely there; on this Mac or an SSH host the installed one only reads. They log in for sandboxes through sbx secrets (an API key on standard input; ChatGPT's sign-in for Codex; for Claude a subscription token from `claude setup-token`, run in a throwaway sandbox of the `claude` kit, kept as an sbx custom secret for api.anthropic.com behind a fixed `CLAUDE_CODE_OAUTH_TOKEN` placeholder — sbx's own OAuth covers only OpenAI locally), which the sandbox proxy adds to their requests — the key never enters a sandbox. A project picks them like any agent — done; checked live in sbx kits up to logging in. Next: a full task with a logged-in Claude and Codex; ACP agents in sandboxes; more kits (copilot, opencode, kiro, cursor).

**Done when** a task goes from `@lead` to Claude Agent on an SSH host and on to Codex in a sandbox, and both finish their parts.

## Stage 4 — Calls (1–1.5 weeks)

- Port from Siri+: call audio capture, microphone, on-device speech recognition, glossaries, recording, call detection, materials.
- They become `CallAudioSensor`; hints and summaries are the `@calls` and `@summarizer` agents.
- Hint overlay as in the mockups; import Siri+ meeting and chat history.

Done so far, written anew (Siri+ isn't on this Mac): module `Calls` transcribes on the Mac with Speech's analyzer — SpeechTranscriber where the language has it, DictationTranscriber otherwise (Russian among them), the language's model downloaded the first time; the microphone is "Me", what the Mac plays (ScreenCaptureKit, AI Studio's own sound left out) is "Others". Meetings and their lines are kept (`Meeting`, `MeetingLine`), titled after the calendar event happening now; the Calls section records (language, microphone only or both sides), shows the transcript live, and when a call ends the default agent sums it up — summary, decisions, action items, open questions — the only step that sends the words out. Record from the menu bar too; meetings are in Spotlight. Checked: English and Russian speech from `say` transcribed in tests; the page in the demo. Not yet: a real call (microphone and screen-audio permissions), call detection, hints during the call, glossaries, keeping the audio. **Hidden for now** (the user's decision, 2026-12-01: not needed yet): the section, its menu bar item and ⌘K leave it out; `-StudioCalls YES` shows it.

**Done when** AI Studio does everything Siri+ 0.6.3 does. Then a last Siri+ release points to AI Studio.

## Stage 5 — Automations and the feed (2 weeks)

- Event bus and triggers: schedule, new commits, calendar event, Focus, Shortcuts.
- Automations screen: rules, limits, run history.
- Feed: agents' results and the approval queue; notifications only for what matters.
- `@reviewer`: git tools and Claude Code as a sub-agent.

Done so far: automations (`Automation`, `AutomationRun` in `Store`) with a schedule (every N minutes, or a time on chosen weekdays) or new commits on a branch of the project's main repository (`GitCommits` on the project's host; the first look only remembers the head); a daily limit; checked every minute while AI Studio is open. A run is a task in its project given to the automation's agent — with the new commits' log and range for a commit trigger — so it goes through approvals, the Inbox and the diff; without a project it is a chat. Automations page (a ready-made "Review new commits" per project, editor, on/off, run now, the last runs) and the Feed (each run, its task's status and the agent's last words). Notifications when an automation's task finishes or waits for the user. Not yet: Claude Code as a sub-agent; a live run with a real model.

Calendar and Shortcuts triggers — done: "before a calendar event" (so many minutes before events whose title fits, all-day ones left out; the agent gets the event's title, time, place, notes and who is invited; each occurrence once, through EventKit) and "from Shortcuts" (the "Run Automation" App Intent with the automation as an entity, also in Siri's phrases); Focus, places and the rest come through Shortcuts' own automations running that action rather than a Focus filter of our own. Checked with tests and the app's intent metadata; not yet run from a real Shortcuts automation or before a real event.

**Done when** new commits get reviewed on their own and the result lands in the feed.

## Stage 6 — Apple integration (1–1.5 weeks)

- App Intents: "Hey Siri, ask AI Studio", Shortcuts actions (Ask, Run agent, Listen to call). — Ask done: `AskStudioIntent` with the default agent on read-only tools (nothing can be approved from Siri, so changes are declined), the answer spoken and kept as a chat; phrases in English and Russian. Not yet tried through Siri. Run agent done as "Give a Task to an Agent" (a project and an agent picked from AI Studio's own, the task started at once as Hand Off does; what the agent wants to change asks in the Inbox) and "Run Automation"; not yet run from Shortcuts. Listen to call comes with stage 4.
- Foundation Models backend for cheap on-device background work — done: the "Apple (on this Mac)" provider (text only: the framework would run tools past the gate, so none are offered) and chat titles named on-device when the model is there; not yet run here (the model was still downloading).
- EventKit (Calendar, Reminders) tools; Notes through Shortcuts — EventKit done: `calendar_events`, `reminders` (read), `create_event`, `create_reminder`, `complete_reminder` (write, through the gate), access asked the first time; not yet tried on a real calendar.
- Spotlight indexing of meetings and chats; Focus filters. — chats done (title and what was said; a result opens the chat), meetings come with stage 4; Focus filters to come.

## Stage 7 — Release (1 week)

- Developer ID signing, notarization, disk image.
- Self-update from GitHub releases (ported from Siri+) or Sparkle. — done, written anew (Siri+ isn't on this Mac): module `Updates` reads the latest release (the GitHub token from Settings while the repository is private), downloads `AIStudio-<version>.zip`, checks it against its `.sha256` and the app in it against this copy's designated requirement (the same certificate), and swaps it in after AI Studio quits; "Check for Updates…" in the app menu, a daily check that can be turned off in Settings → Appearance, nothing installed without "Install and Reopen". `scripts/release.sh <version>` builds, signs and packs a release, and refuses an ad-hoc one; `.github/workflows/release.yml` does it on a `v*` tag with the `STUDIO_SIGNING_P12` secrets. Checked end to end on real builds with a throwaway certificate (`LiveUpdateTests`, `STUDIO_UPDATE_E2E`): a 0.1.0 copy became 0.1.1, an ad-hoc copy refused it. Not yet: a real release on GitHub.
- README, landing page, short video.

## Not in the first release

A macOS VM as a full sandbox for Apple projects. Activity watching, long-term memory, Telegram access, on-screen pointer, full computer control, a full code editor (AI Studio shows code and diffs; editing happens in the user's editor). They come after stages 3–5 are part of daily use.

## Decisions

| Decision | Choice |
|---|---|
| Platform | macOS 26+, Swift 6, SwiftUI — macOS only. Not Rust: the value is in Apple frameworks (SwiftUI, Liquid Glass, App Intents, Foundation Models, Speech, ScreenCaptureKit) that only Swift reaches natively |
| Vendor independence | No provider or agent tool is required: models are switchable per agent, OpenAI-compatible servers are first-class |
| Code | View and diff only; a full editor is out of scope |
| Work model | Projects → tasks → agents, coordinated by `@lead`; each project runs in one environment: local, SSH or sandbox (Docker; Apple Containerization later). Xcode, simulators and devices: an MCP server on the Mac |
| License | Apache-2.0 |
| Dependencies | Few and deliberate: MCP Swift SDK, GRDB, CodeEditSourceEditor (the code editor, tree-sitter based) |
| Storage | SQLite |
| Bundle ID | `tech.ai-da.studio` |
| Default icon | Lunar halo with mock moons (variant C) in graphite and white, matching the monochrome interface; flat variant E at 16–32 px, also graphite |
| Visual style | Neutral dark and light themes after JetBrains New UI, like ai-editor: dark grey or white surfaces, blue accent (#3574F0), amber for what waits for the user, green and red for outcomes only. The brand (ai-da sky, navy, the spark) lives in the app icon and the mark. Rounded wordmark; Liquid Glass sidebar. Mark: the halo with the spark inside and two mock moons, one of which circles the ring while an agent thinks |
| Alternate icons | Lunar halo A, B, D; Crown and Eclipse from the first series |
