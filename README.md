<p align="center"><img src="docs/images/icon.png" width="128" alt="AI Studio icon"></p>

<h1 align="center">AI Studio</h1>

<p align="center">A local control center for AI agents that develop and run your projects, on macOS.</p>

<p align="center"><a href="https://github.com/ai-da-tech/ai-studio/releases/latest"><b>Download for macOS 26</b></a> · <a href="https://github.com/ai-da-tech/editor">AI Studio Code, the editor alone</a></p>

![A task in AI Studio: the lead agent splits the goal into subtasks for other agents, the tracker's comments and status come in](docs/images/tasks.png)

AI Studio is not another chat window. It lets agents work on real projects — their code, runs, debugger, terminals, and the places those projects live (this Mac, an SSH host, a Docker Sandbox, an Apple container) — while you keep control: every action that writes or reaches outside is shown with its tool, arguments and environment and waits for your approval, and everything agents do is kept in the task's history.

```text
Task or incident (yours, or from GitHub, GitLab, Jira, Linear)
   → an agent studies the code, runs and logs
   → explains the problem and proposes a fix: commands or a diff
   → asks before anything risky, and runs it in the project's environment
   → checks the result; you accept the diff
   → commit and pull request after a separate confirmation; the answer goes back to the tracker
```

> **Status:** early development; 0.1.0 is the first public build. The plan is in [docs/AI_STUDIO_PRODUCT_PLAN_RU.md](docs/AI_STUDIO_PRODUCT_PLAN_RU.md) (product, in Russian) and [docs/ROADMAP.md](docs/ROADMAP.md) (architecture and progress); a map of the screens is in [docs/SCREENS.md](docs/SCREENS.md).

## A look

| Code, with language servers, runs and the debugger | Git: the log, branches, changes and commits |
|---|---|
| ![The code editor inside a project](docs/images/code.png) | ![The Git view](docs/images/git.png) |

| Local models: find, download and run open models on this Mac | |
|---|---|
| ![Local Models: Hugging Face searched, with what each model needs of this Mac's memory](docs/images/local-models.png) | |

## Install

Download `AIStudio-<version>.dmg` from [Releases](https://github.com/ai-da-tech/ai-studio/releases/latest), open it and drag **AI Studio** to Applications. It needs macOS 26; the build runs on Apple silicon and Intel (local models want Apple silicon). The build is signed with a local certificate, not notarized: the first time macOS stops it, choose Open Anyway in System Settings → Privacy & Security. After that it updates itself from this repository's releases. To build the disk images yourself: `bash scripts/make-dmg.sh 0.1.0` puts `AIStudio-0.1.0.dmg` and `AIStudioCode-0.1.0.dmg` in `dist/0.1.0/`.

## Who it is for

macOS developers and tech leads, and small teams without a platform team, who use Claude Code, Codex or local models, work with remote servers, sandboxes and containers, and may not send their code or logs to a cloud model.

## Principles

- **Local-first.** Data and execution stay on your Mac or the host you choose. Apache-2.0, no hosted backend.
- **Any model.** Cloud APIs (Anthropic, OpenAI, Gemini, DeepSeek, xAI, OpenRouter), local OpenAI-compatible servers (Ollama, LM Studio), the model built into macOS, and coding agents (Claude Code, Codex, any Agent Client Protocol agent). No provider is privileged; each agent has its own model.
- **Read first, act with consent.** Every tool declares a risk (`read` / `write` / `external`); anything above `read` goes through the permission gate.
- **The project is the context.** Its repositories, environment, agents and team, MCP servers and task sources live together.
- **History over magic.** Actions, approvals, commands, results and costs are kept.

## What works today

Done and checked live, details in the roadmap:

- Projects of one or more repositories, working on this Mac, over SSH, in a Docker Sandbox (`sbx`) or in an Apple container.
- Tasks passed from agent to agent with their context; a project team with a coordinator and per-agent models, tools and price limits; cost accounting.
- Built-in tools for files, shell, git, runs and debugging; MCP servers per project, with a catalog; the permission gate with modes as in Claude Code (Manual, Accept edits, Plan, Auto; ⇧Tab), a starting mode per role and per-agent "always allow".
- Claude Code, Codex and ACP agents as project agents, in their own sandbox or through their ACP adapters.
- A browser agents check their work in: they open the app they run, read the page as numbered controls, click, type, read the console and take screenshots — from where the project lives, through a sandbox's network rules.
- Task sources: GitHub issues, pull requests and failing CI, Linear, Jira, GitLab; publishing accepted changes as a branch and pull request.
- Run configurations, a debugger (DAP) for Go, Python, JS/TS, C#, C/C++, Rust, Dart/Flutter, Java, Kotlin and Swift, language servers, and terminals — on the Mac and in sandboxes; published sandbox kits on Docker Hub.
- Code navigation with VS Code's keys (Navigate menu): Go to Definition (F12, ⌘-click), Go to Implementations (⌘F12), Find Usages (⇧F12) as a list by file with each line, Go to Symbol in File (⌥⌘O) and in Project (⌘T), Go to Line (⌃G), Go Back and Forward (⌃- and ⌃⇧-) — in both apps.

Not there yet: database and Kubernetes connections for agents, a full end-to-end check from issue to pull request in the app's window, a security review.

## Build

Requires macOS 26 and Xcode 26 or newer.

```sh
swift test --package-path Packages/StudioKit   # core tests
bash scripts/build.sh                         # Debug app in build/
open build/Build/Products/Debug/AIStudio.app

STUDIO_SCHEME=AIStudioCode bash scripts/build.sh   # AI Studio Code, the editor alone
open build/Build/Products/Debug/AIStudioCode.app
```

Or open `AIStudio.xcodeproj` and run the **AIStudio** or **AIStudioCode** scheme.

**AI Studio Code** is AI Studio's editor on its own, built from the same sources: a plain code editor for folders, as VS Code opens them — a folder's files in the code editor with its language servers, Git, the terminal, runs and the debugger; no projects, agents, tasks, chats, databases or clusters. File → Open Folder… (⌘O), Open Recent and New Window (⇧⌘N), a window for each folder; with none, the welcome lists the recent ones. A folder dropped on its Dock icon, opened with it from Finder or given to `open -a "AI Studio Code" <folder>` opens in a window. Each folder's breakpoints, run configurations and layout are kept in the editor's own `AI Studio Code/editor.sqlite`, apart from AI Studio's projects. Its releases are in its own repository, [ai-da-tech/editor](https://github.com/ai-da-tech/editor), where it updates itself from.

A release is built here and published with `bash scripts/publish-release.sh <version>`: from a clean main that is pushed, it builds and signs both apps and makes the `v<version>` release of each — AI Studio's here, AI Studio Code's in ai-da-tech/editor — with its disk image and update archive. `bash scripts/make-dmg.sh <version> [folder]` builds the same disk images without publishing anything.

macOS forgets microphone and screen-recording permissions when an app's signature changes, and ad-hoc signatures change with every build. Run `bash scripts/make-signing-identity.sh` once to create a stable local certificate that `scripts/build.sh` then uses.

## Layout

```
App/                      shared by both apps: the project page, editor, Git, runs, debugger, terminal, settings
Studio/                   AI Studio only: agents, tasks, chats, calls, databases, Kubernetes, containers, menu bar
Editor/                   AI Studio Code only: its app and window
Config/                   Info.plist and entitlements
Packages/StudioKit/       the core, built and tested without the app
  Sources/AgentKit/       agent loop, tools, permission gate, model protocol
  Sources/Providers/      model providers
  Sources/AgentClients/   Claude Code, Codex and ACP agents
  Sources/Orchestration/  tasks, teams, hand-offs
  Sources/Environments/   this Mac, SSH, Docker Sandboxes, Apple containers
  Sources/Running/, Debugging/, LanguageServers/, Terminals/, CodeEditing/
  Sources/MCPKit/, TaskSources/, Store/, Secrets/, Updates/
kits/                     sbx kits for sandboxes (published by scripts/publish-kits.sh)
docs/                     product plan, roadmap, screen map
scripts/                  build, signing, kits, icons
```

## License

[Apache License 2.0](LICENSE)
