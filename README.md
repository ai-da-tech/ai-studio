<p align="center"><img src="docs/images/icon.png" width="128" alt="AI Studio icon"></p>

<h1 align="center">AI Studio</h1>

<p align="center">A local control center for AI agents that develop and run your projects, on macOS.</p>

<p align="center"><a href="https://github.com/ai-da-tech/ai-studio/releases/latest"><b>Download for macOS 26</b></a> · <a href="https://github.com/ai-da-tech/editor">AI Studio Code, the editor alone</a></p>

![A task in AI Studio: the lead agent splits the goal into subtasks for other agents, the tracker's comments and status come in](docs/images/tasks.png)

AI Studio is not another chat window. It lets agents work on real projects — their code, runs, debugger, terminals, and the places those projects live (this Mac, an SSH host, a Docker Sandbox) — while you keep control: every action that writes or reaches outside is shown with its tool, arguments and environment and waits for your approval, and everything agents do is kept in the task's history.

<p align="center"><img src="docs/images/at-a-glance.png" alt="At a glance: one native process; about 60 MB at rest and 115 MB with a project open; a 72 MB download; four places to run, two of them VMs; three risk levels behind one permission gate"></p>

## How a task goes

```mermaid
flowchart LR
    subgraph In["1 · Tasks come in"]
        direction TB
        Own["Your own tasks"]
        Trackers["GitHub issues, pull requests, failing CI<br/>GitLab · Jira · Linear"]
    end
    Queue["The project's queue<br/>in AI Studio"]
    Lead["Lead agent<br/>splits the goal, hands parts<br/>to the team's agents"]
    subgraph Box["2 · Sandbox — a VM with its own clone of the repository"]
        direction TB
        Work["Agents code, run, test, debug<br/>and check the app in a browser"]
        Net["Network only through<br/>the sandbox's rules"]
    end
    Gate{"Anything that writes<br/>or reaches outside<br/>waits for your approval"}
    Review["You review the diff"]
    Out["3 · Out: branch, commit,<br/>pull request"]
    Back["The answer and status<br/>go back to the tracker"]
    Watch["4 · Agents keep watching<br/>CI, review comments,<br/>morning scenarios"]

    Own --> Queue
    Trackers --> Queue
    Queue --> Lead --> Work
    Work --- Net
    Work --> Gate --> Review --> Out --> Back
    Out -.-> Watch
    Watch -. "a fix needed" .-> Queue
```

1. **Tasks come in.** You write them, or a project's task sources bring them: GitHub issues, pull requests waiting for review and failing CI, GitLab, Jira and Linear. A task made here can go to Jira too, assigned to a person there. Comments and status changes in the tracker keep arriving in the task's history.
2. **Work happens in a sandbox.** A project can live in a Docker Sandbox: a virtual machine with its own clone of the repository, its own processes and a network that reaches only what its rules allow. Agents build, run, test, debug and open the app in a browser there — your Mac's files, keys and other projects are out of their reach. Everything they do is kept in the task's history.
3. **Results come out with your consent.** Every action that writes or reaches outside waits for your approval with its tool, arguments and environment; you accept the diff, and only then it becomes a branch, a commit and a pull request. The answer and the new status go back to the tracker.
4. **Agents keep watching.** Task sources follow what happens next — CI failing on the branch, changes asked in a review — and bring it back to the queue as a task; automations are scenarios an agent answers on a schedule, only reading, such as what fell over in a cluster overnight, their answers in the Feed. A task done in one project can be passed on to another, such as the code to the project that deploys it.

> **Status:** early development; 0.5.63 is the latest build. The plan is in [docs/AI_STUDIO_PRODUCT_PLAN_RU.md](docs/AI_STUDIO_PRODUCT_PLAN_RU.md) (product, in Russian) and [docs/ROADMAP.md](docs/ROADMAP.md) (architecture and progress); a map of the screens is in [docs/SCREENS.md](docs/SCREENS.md).

## A look

| Code, with language servers, runs and the debugger | Git: the log, branches, changes and commits |
|---|---|
| ![The code editor inside a project](docs/images/code.png) | ![The Git view](docs/images/git.png) |

| Local models: find, download and run open models on this Mac | |
|---|---|
| ![Local Models: Hugging Face searched, with what each model needs of this Mac's memory](docs/images/local-models.png) | |

## Install

Download `AIStudio-<version>.dmg` (and `AIStudioCode-<version>.dmg` for the editor alone) from [Releases](https://github.com/ai-da-tech/ai-studio/releases/latest) and open it. It needs macOS 26; the build runs on Apple silicon and Intel (local models want Apple silicon).

The build is signed with a local certificate, not notarized, so macOS stops a downloaded copy until it's taken out of quarantine. Either double-click **Install.command** in the disk image — it copies the app to Applications, takes it out of quarantine and opens it — or run it in Terminal (quit the app first if it's open):

```sh
bash /Volumes/AIStudio-<version>/Install.command
bash /Volumes/AIStudioCode-<version>/Install.command
```

If you dragged the apps to Applications yourself, take them out of quarantine:

```sh
xattr -dr com.apple.quarantine /Applications/AIStudio.app
xattr -dr com.apple.quarantine "/Applications/AIStudio Code.app"
```

(`sudo` before `xattr` if it says Permission denied; Open Anyway in System Settings → Privacy & Security works too.) To check that nothing is left in quarantine — no output means it's done:

```sh
xattr -r /Applications/AIStudio.app "/Applications/AIStudio Code.app" | grep quarantine
```

Before 0.4.7 the editor was `AIStudioCode.app`; Install.command removes that copy, and if you drag the app in yourself, delete it: `rm -rf /Applications/AIStudioCode.app`. After the first install each app updates itself from its releases (AIStudio Code from ai-da-tech/editor).

To build the disk images yourself: `bash scripts/make-dmg.sh 0.5.63` puts `AIStudio-0.5.63.dmg` and `AIStudioCode-0.5.63.dmg` in `releases/0.5.63/`, where `publish-release.sh` keeps them too.

## Who it is for

macOS developers and tech leads, and small teams without a platform team, who use Claude Code, Codex or local models, work with remote servers, sandboxes and containers, and may not send their code or logs to a cloud model.

## Principles

- **Local-first.** Data and execution stay on your Mac or the host you choose. Apache-2.0, no hosted backend.
- **Any model.** Cloud APIs (Anthropic, OpenAI, DeepSeek, OpenRouter), local OpenAI-compatible servers (Ollama, LM Studio), the engines on this Mac (mistral.rs, llama.cpp), and coding agents (Claude Code, Codex, any Agent Client Protocol agent). No provider is privileged; each agent has its own model.
- **Read first, act with consent.** Every tool declares a risk (`read` / `write` / `external`); anything above `read` goes through the permission gate.
- **The project is the context.** Its repositories, environment, agents and team, MCP servers and task sources live together.
- **History over magic.** Actions, approvals, commands, results and costs are kept.

## Where agents work, and what they can reach

Keys and decisions stay on the Mac: built-in agents call their models from AI Studio, a sandbox gets placeholders instead of keys, and code leaves only through your push from the Mac. In a Docker Sandbox the agent works on a private clone of the repository inside a microVM of its own, behind the sandbox's network rules; on this Mac and on an SSH host the permission gate is what stands between it and everything else.

## What works today

Done and checked live, details in the roadmap:

- Projects of one or more repositories, working on this Mac, over SSH or in a Docker Sandbox (`sbx`).
- Tasks passed from agent to agent with their context; a project team with a coordinator and per-agent models, tools and price limits; cost accounting.
- Built-in tools for files, shell, git, runs and debugging; MCP servers per project, with a catalog; the permission gate with modes as in Claude Code (Manual, Accept edits, Plan, Auto; ⇧Tab), a starting mode per role and per-agent "always allow".
- Claude Code, Codex and ACP agents as project agents, in their own sandbox or through their ACP adapters.
- A browser agents check their work in: they open the app they run, read the page as numbered controls, click, type, read the console and take screenshots — from where the project lives, through a sandbox's network rules.
- Task sources: GitHub issues, pull requests and failing CI, Linear, Jira, GitLab; publishing accepted changes as a branch and pull request.
- Run configurations, a debugger (DAP) for Go, Python, JS/TS, C#, C/C++, Rust, Dart/Flutter, Java, Kotlin and Swift, language servers, and terminals — on the Mac and in sandboxes; published sandbox kits on Docker Hub.
- Code navigation with VS Code's keys (Navigate menu): Go to Definition (F12, ⌘-click), Go to Implementations (⌘F12), Find Usages (⇧F12) as a list by file with each line, Go to Symbol in File (⌥⌘O) and in Project (⌘T), Go to Line (⌃G), Go Back and Forward (⌃- and ⌃⇧-) — in both apps.

- Databases and infrastructure on the project's own pages, and for its agents through MCP servers built into AI Studio (no Node.js): PostgreSQL, MySQL and MariaDB, SQL Server, ClickHouse, Redis, MongoDB, Kafka, RabbitMQ, S3, Vault and Kubernetes — data, structure, overview, users and roles, replication; read-only unless the project allows changes.
- Containers and Docker engines on this Mac (AI Studio's own, Colima and others): containers, images, volumes, ports and clean-up; local models found on Hugging Face and run with llama.cpp or mistral.rs.
- Updates from GitHub releases for both apps: found once a day and from the menu, checked against the release's SHA-256 and the copy's signature, installed when you say so. AI Studio Code's update from 0.2.0 to 0.3.0 was run against its real releases.
- Light on memory: one native process. Measured on a Release build (2026-12-12): about 60 MB at rest and 115 MB with a project and a file open, plus a few MB for the language server; AI Studio Code alike. Agents' own programs (Claude Code, Codex) add what they take themselves.

New, tested but not yet tried live with two agents at once: tasks of one project side by side, each in its own git worktree on its own branch, made where the project runs (Edit Project → General).

New, not yet tried on a real call: Calls — a call (Zoom, Teams, Meet in a browser, any app) transcribed on this Mac as it goes, both sides; select words and an agent of yours gives a hint, in the window or a floating panel kept out of screen sharing; when it ends, a summary and tasks you pick for a project.

Not there yet: a full end-to-end check from issue to pull request in the app's window, a security review.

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

To check chat scrolling, build the Debug app and run these commands in a graphical macOS session.
Each check starts its own demo with simulated agent output. Leave the demo window visible and untouched.

```sh
bash scripts/check-chat-scroll.sh             # follow eight commands and a streamed answer
bash scripts/check-chat-scroll.sh --reading   # hold a reading position and return to the end
bash scripts/check-chat-scroll.sh --long      # follow 15 commands and 480 Markdown sections
```

All three checks report geometry in points and require display callbacks from the demo window. In reading mode, the scripted jump to the top contributes to
`backwards`. Check `drift` while new text arrives and `endGap` after returning. Display callbacks
measure scheduling delays and cannot establish how many frames reached the screen.

Run `python3 scripts/check-monitoring.py` after building the Debug app to test Prometheus, Grafana
and Sentry over MCP stdio. A loopback HTTP server checks the request path, bearer token and decoded
query with a literal plus, an ampersand and Cyrillic text. No service credentials are required.

**AI Studio Code** is AI Studio's editor on its own, built from the same sources: a plain code editor for folders, as VS Code opens them — a folder's files in the code editor with its language servers, Git, the terminal, runs and the debugger; no projects, agents, tasks, chats, databases or clusters. File → Open Folder… (⌘O), Open Recent and New Window (⇧⌘N), a window for each folder; with none, the welcome lists the recent ones. A folder dropped on its Dock icon, opened with it from Finder or given to `open -a "AIStudio Code" <folder>` opens in a window. Each folder's breakpoints, run configurations and layout are kept in the editor's own `AI Studio Code/editor.sqlite`, apart from AI Studio's projects. Its releases are in its own repository, [ai-da-tech/editor](https://github.com/ai-da-tech/editor), where it updates itself from.

A release is built here and published with `bash scripts/publish-release.sh <version>`: from a clean main that is pushed, it builds and signs both apps and makes the `v<version>` release of each — AI Studio's here, AI Studio Code's in ai-da-tech/editor — with its disk image and update archive. `bash scripts/make-dmg.sh <version> [folder]` builds the same disk images without publishing anything.

If an upload stops, run `bash scripts/publish-release.sh <version> --resume` from the same commit. Both drafts use the saved files in `releases/<version>/`. The script checks existing asset digests and stops on a mismatch. Run `bash scripts/check-release-resume.sh` to simulate an interrupted upload and an interrupted publication locally.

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
  Sources/Environments/   this Mac, SSH, Docker Sandboxes
  Sources/Running/, Debugging/, LanguageServers/, Terminals/, CodeEditing/
  Sources/MCPKit/, StudioServers/, TaskSources/, Store/, Secrets/, Updates/
  Sources/Dictation/, Calls/
  Sources/Databases/, Kube/, Kafka/, RabbitMQ/, S3/, Vault/, Containers/, LocalInference/
kits/                     sbx kits for sandboxes (published by scripts/publish-kits.sh)
docs/                     product plan, roadmap, screen map
scripts/                  build, signing, kits, icons
```

## License

[Apache License 2.0](LICENSE)
