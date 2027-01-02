<p align="right"><b>English</b> · <a href="README.ru.md">Русский</a></p>

<h1 align="center">AI Studio</h1>
<p align="center"><strong>Give agents an issue. Review the code. Ship the fix.</strong><br>
A native macOS workspace for tasks, coding agents, debugging and Git.</p>

<p align="center">
  <a href="https://github.com/ai-da-tech/ai-studio/releases/latest"><strong>Download AI Studio</strong></a> &nbsp; · &nbsp;
  <a href="https://github.com/ai-da-tech/editor/releases/latest">Get the standalone editor</a> &nbsp; · &nbsp;
  <a href="docs/DEVELOPMENT.md">Build from source</a>
</p>

[![AI Studio tour showing task delegation, source code, Git review and local model selection](docs/media/tour-en.gif)](https://raw.githubusercontent.com/ai-da-tech/ai-studio/main/docs/media/tour-en.mp4)

<p align="center">
  <a href="https://raw.githubusercontent.com/ai-da-tech/ai-studio/main/docs/media/tour-en.mp4">Download the 20-second tour · MP4 · 1080p</a>
  &nbsp; · &nbsp; <a href="#screenshots">View screenshots</a>
</p>

## What’s new in 0.8.0

**Mobile devices in both apps.** Click the phone beside Run and Debug. Choose an iOS simulator, an Android emulator or a connected Android phone. Move the screen to its own window to make room for code. Your zoom level and unsent text stay with the device when you dock it again.

![Device screen docked in the editor and in a separate window](docs/images/device-window.svg)

**AI Studio inspectors.** Browse processes on an iOS simulator in Device Inspector. In Application Inspector, choose Open JSON Report to review provider availability or investigate an error from a saved REA report. Reopening a report does not restore access to the original process. [Format coverage and limitations](docs/REA.md).

![Information available from saved REA reports](docs/images/rea-reports.svg)

## From a failing check to a pull request

A build fails while you're working on another feature. AI Studio can turn that failed GitHub Actions run into a task, give it a separate Git worktree and keep the investigation alongside the code. Your current branch stays where it is.

| What you do | What you can see |
| --- | --- |
| **Bring in the issue** from GitHub, GitLab, Jira or Linear. | The original request, new comments and status changes in the task history. |
| **Delegate the investigation** to the project lead. | Subtasks, owners, tool calls and costs. Choose a model, tools and budget for each agent. |
| **Reproduce the failure** on your Mac, over SSH or in a Docker Sandbox. | Run output, breakpoints, terminal sessions and browser checks in the project's environment. |
| **Review the patch** and select the files to commit. | A line-by-line diff before you publish a branch or pull request. Send the result back to the tracker. |

## Screenshots

Select a screenshot to see it at full resolution.

| [![Task history with separate development and review assignments](docs/images/tasks.png)](docs/images/tasks.png) | [![Swift source, minimap and project files in the editor](docs/images/code.png)](docs/images/code.png) |
| --- | --- |
| **Follow the handoff.** See who owns each subtask and what changed in the tracker. | **Work alongside agents.** Jump to definitions, inspect warnings and run tests in the same project. |
| [![Changed files and a Git diff with additions and deletions](docs/images/git.png)](docs/images/git.png) | [![Local model search with memory estimates](docs/images/local-models.png)](docs/images/local-models.png) |
| **Choose what ships.** Review individual lines and leave unrelated files out of the commit. | **Check the fit before downloading.** Compare model sizes and memory requirements on your Mac. |

## What you can do

**AI Studio Code** opens a folder as a project. Both apps include the editor, Git, terminal, run configurations, debugging and mobile devices. **AI Studio** also includes agents, tasks, chats, calls, models and infrastructure tools.

| Goal | Where to start |
| --- | --- |
| Understand a codebase | Browse the file tree, search symbols, jump to definitions and find references. Inspect diagnostics and file history. Preview changes before applying a rename. |
| Run and debug | Pick a launch configuration or an entry point. Use the bottom panel for terminals, command output, breakpoints, call stacks, variables and watches. |
| Prepare a change | Compare files in Git, select changes for a commit and inspect branches and history. Use separate worktrees for parallel work. |
| Coordinate a team | Open a task on the board, attach files and choose an assignee. Use [Goal overview](#coordinating-agents) to check dependencies, queues, limits and model usage. |
| Follow an issue | Configure a source and filter in the project. Compare comments, attachments and status. Enable write-back separately. When reporting to Jira, review the transition and confirm any file upload. |
| Discuss work | Choose a model and context for a chat. Record calls, review transcripts and summaries, or use dictation to enter text. |
| Connect tools | Choose a provider, local model or external agent. Configure project MCP servers, permissions and scheduled checks. Review results in the Inbox. |
| Inspect an environment | Work on the Mac, over SSH or in a sandbox. Inspect databases, queues, containers, Kubernetes resources and logs through project connections. |

[Screen and settings guide in Russian](docs/SCREENS.md) · [Install](#install) · [First task](#try-a-first-task)

### Mobile devices and Flutter

Click the phone icon beside Run and Debug to open **Mobile Devices** alongside the editor. Click the screen to tap or drag to swipe. Use the field below the screen to send text to a focused input. Android text input supports ASCII.

| [![iOS Simulator alongside Swift code](docs/images/mobile-ios.png)](docs/images/mobile-ios.png) | [![Android screen and device controls in the editor](docs/images/mobile-android.png)](docs/images/mobile-android.png) |
| --- | --- |
| **iOS.** Install a simulator runtime in Xcode and AXe through AI Studio’s Components window. Pick an iPhone or iPad and press ▶. | **Android.** Create an AVD in Android Studio or connect a phone with USB debugging. Select the emulator in the device list, optionally choose the back camera under ⚙, then press ▶. Close the panel with × from any tab. |

- Android emulators support rotation, automatic orientation and GPS coordinates. A camera override applies to one launch. The panel refreshes the screen periodically through adb. Closing the panel leaves the device running. Use the power icon to shut it down.
- For the Mac webcam, select **Mac camera (webcam0)** before starting the AVD. Open Camera and finish the first-run location prompt. Preview starts after this step. Run `bash scripts/check-flutter-emulator.sh --webcam` to check frame delivery on a disposable Android 36.1 emulator without saving photos.
- Click the target icon **Use for Flutter** before launching. Existing sessions stay on their original devices. Check the active session name above the debug controls.
- **⌥⌘R** reloads Dart changes while preserving state. You can turn off reload on save in Settings. **⇧⌥⌘R** restarts Dart and resets state. Restart the entire session after native code changes. Flutter handles incremental compilation.
- The elapsed time includes file synchronization and the wait for the debugger response. Expand the console for recent output. Open the widget inspector through DevTools once the Dart VM service is available.
- **iOS Simulator**. Add the [debug client and preview](Examples/SimulatorBridge) to your iOS target. Show `SensorPreview()` inside `#if DEBUG && targetEnvironment(simulator)`. Open **Share Mac sensors** next to the typing field, enter the running app’s bundle ID and enable the camera or BLE. Discovery shows nearby advertisements. For GATT notifications, stop sharing and enter the peripheral, service and characteristic UUIDs. The client polls the latest sample, so rapid events can be missed. System Bluetooth profiles and audio require a physical device.

## Pick your setup

- **Models and agents.** Use a cloud API, a local model server or an on-device engine. Connect external coding agents through the Agent Client Protocol and add project tools through MCP.
- **Infrastructure.** Inspect Kubernetes workloads, container logs, databases and message queues from the project. Schedule a read-only morning check and find the result in Feed.
- **Editor.** Save selected code as a snippet, search with **⇧⌘J** and use **Tab** to move between fields. Open the **{}** menu to draft tests for a selection. Review proposed renames and quick fixes by file before applying them.

<details>
<summary><strong>Supported tools and services</strong></summary>

| Area | Examples |
| --- | --- |
| Local inference | Ollama, LM Studio, llama.cpp |
| Debugging | Swift, Go, Python, JavaScript, TypeScript, Rust, C/C++, C#, Java, Kotlin, Dart and Flutter |
| Data | PostgreSQL, MySQL, MariaDB, SQL Server, ClickHouse, Redis, MongoDB |
| Operations | Docker, Kubernetes, Kafka, RabbitMQ, S3, Vault, Prometheus, Grafana, Sentry |

Language servers, debug adapters and local model engines may require separate installation. The tools available to an agent depend on the project configuration.

</details>

> [!IMPORTANT]
> Choose the agent's permissions with **⇧Tab**. **Plan** explores without changing files. **Manual** asks before edits and most commands. **Accept edits** permits file edits. **Auto** can act without asking.
>
> A remote provider receives the context sent to it, even when your repository is local. For isolation, use a sandbox and review its network rules.

## Editor shortcuts

In **Settings → Editor → Keyboard shortcuts**, choose **AI Studio** (default) or **JetBrains (macOS)**. Open **Customize Shortcuts…**, find an action, click its shortcut and press the new keys. Escape cancels recording and × clears a binding. Each app keeps separate overrides for each profile. Reset only affects the selected profile.

| Action | AI Studio | JetBrains (macOS) |
|---|---|---|
| Go to definition / implementations | F12 / ⌘F12 | ⌘B / ⌥⌘B |
| Find usages | ⇧F12 | ⌥F7 |
| Go to line | ⌃G | ⌘L |
| File / project symbols | ⌥⌘O / ⌘T | ⌘F12 / ⌥⌘O |
| Rename symbol | F2 | ⇧F6 |
| Format file | ⇧⌥F | ⌥⌘L |
| Toggle case | Unassigned | ⇧⌘U |
| Expand / shrink selection | Unassigned | ⌥↑ / ⌥↓ |
| Select next occurrence | Unassigned | ⌃G |
| Move adjacent functions | Unassigned | ⇧⌘↑ / ⇧⌘↓ |
| Next problem | Unassigned | F2 |
| Quick definition | ⌥⌘Space | ⌥Space |

Symbol actions and formatting depend on language server support. Back and forward keep ⌃− and ⌃⇧− because ⌘[ and ⌘] change indentation. Both profiles include these single-cursor commands.

| Keys | Action |
|---|---|
| ⌘D | Duplicate the selection or current line |
| ⌘⌫ | Delete the current line or all lines touched by the selection |
| ⇧⌥↑ / ⇧⌥↓ | Move the current line or selected lines up / down |
| ⇧Return | Start a new line below with the same indentation |
| ⌥⌘Return | Start a new line above with the same indentation |
| ⌃⇧J / ⌥⌘/ | Join lines / toggle block comment |
| ⇧⌘Return / ⌃⇧V | Complete statement / paste with indentation |
| ⌃⌘G | Add cursors to all exact matches of the selection |
| ⌘E / ⌃⌘E | Recent files / edit locations |
| ⌃Tab / ⇧⌘T | Switch tabs / reopen closed tab |
| F3 / ⌘F3 | Toggle bookmark / show bookmarks |
| F1 / ⌘P | Quick documentation / parameter info |
| ⌃T / ⌃⌥O | Refactoring choices / organize imports |
| ⌘I | Edit the selection with AI |

Press Shift twice or ⌃⌘K to search files, project symbols, actions and settings. The **Editor** menu includes Zen, Presentation and Distraction Free modes and named panel layouts. Hold ⌘ while scrolling to adjust the font size.

Enable single-click previews in Editor settings. Double-click or edit to keep a preview. Use the tab menu to pin a file or close nearby tabs. **Code Guides** controls bracket colors, sticky headers, end-of-line language hints and comparison with Git HEAD. By default the marks beside line numbers show edits since the last save. Click a mark to review and revert a block.

**Local History** is opt-in. It keeps up to 30 unencrypted snapshots per local text file up to 1 MB on this Mac, including unsaved edits. The clock with a checkmark opens the comparison, labels, selectable version text and restore controls. For a deleted file, reopen its path through Recent Files and choose a snapshot. Recovery never overwrites an existing file. Turning history off keeps existing snapshots. Clear them in the file history window.

Right-click code to draft tests or explain a diagnostic. Check the displayed source before generating. AI Studio Code uses the on-device model when available. AI Studio also offers a configured provider or a new task for a selected agent. Review the proposed blocks and choose **Apply Selected Changes**. Sending to an agent starts a normal project task with its own permissions.

Selection expansion, statement completion and moving adjacent functions use text rules for common constructs. They may miss complex declarations. Refactoring choices, hints and symbols depend on the language server.

Use **Restore Block** in Local History to restore one change. You can also enable Git authors for the current line in unmodified files.

## Install

Both apps require **macOS 26 or later on Apple silicon (arm64)**. They share a local snippet library.

| Download | Choose it for |
| --- | --- |
| [**AI Studio**](https://github.com/ai-da-tech/ai-studio/releases/latest) | Projects, agents, task boards, infrastructure and the full editor. |
| [**AI Studio Code**](https://github.com/ai-da-tech/editor/releases/latest) | Opening a folder with **⌘O** and working with code, Git, terminal, run configurations and the debugger. |

Download the **DMG** for your app and open it. The builds use a local signing certificate and have no Apple notarization. Verify the download against its published SHA-256 checksum. The included **Install.command** copies the app to Applications and removes the quarantine flag. Each app checks its own release channel for updates.

## Try a first task

1. In AI Studio, choose **File → Add Project…** and select a repository.
2. Open **Agents → Providers** and choose a provider and model. For tracker integration, add a source under **Edit Project → Task Sources**.
3. Choose **New Task**, switch to **Plan** and start with a question you can verify.

   > Find where this project validates user input. Show me one edge case the tests miss, the files involved and the command to run the relevant tests.

4. Inspect the proposed plan. Switch to **Manual** when you're ready to approve edits. Run the tests and open **Git → Changes** to review the result.

## Coordinating agents

New top-level tasks you create start with **Single agent** enabled. Turn it off in the task panel to let the project coordinator delegate. Turning it back on stops other active agents in that goal and cancels automatic handoffs. Tool approvals still apply.

- **Consult** with `ask_agent` to get a second opinion while keeping the current assignee. **Hand off** with `hand_off` to continue the same task with another agent. The handoff menu shows each agent’s running task count across this project.
- The coordinator can use `create_task` to start independent subtasks, then `hand_off_task` to send an existing one for review. Reports queue while the coordinator is busy. It can accept a result with `set_status` or send back specific findings.
- Under **Task dependencies**, link a prerequisite within the project. Completing it does not start the dependent task. For automatic sequencing, use **Task cascade**. For example, a reviewer can end with `PASSED` to advance, `FIX` with findings to return to development within the retry limit, or `BLOCKED` to pause for input.

Open **Goal overview** in the top-level task panel. Select a title to inspect its task. The overview shows unfinished prerequisites, shared working copies and overlapping files recorded by active task journals. Two minutes without activity is a reason to check the task journal before retrying. A long build can be quiet too.

Set optional warning thresholds for elapsed minutes since creation (including pauses) and tokens for the goal and its descendants (including cache reads). Zero disables a threshold. Warnings appear in the overview and leave running work alone. Usage is grouped by agent, provider and model. The ≈ symbol marks groups containing estimates. A usage record can cover several requests.

**Goal automation** is off by default and lasts for the workspace session. Turn off Single executor, enable automatic starts and explicitly queue an unassigned direct child with Queued status. A task with no outstanding prerequisites can start immediately. Opening a queued task moves it to review and cancels its automatic start.

Pick one agent or enable least-busy selection and select eligible agents. Each request captures the selection when queued. At launch the agent with the fewest running project tasks wins, with ties broken by agent ID.

You can independently enable a one-time stop for the goal and its descendants at either threshold. Checks run every five seconds against recorded usage, so spending can exceed the threshold. Stopping clears pending automatic starts. Enable the stop again when resuming work.

The queue and agent selection are stored locally. After a restart, open Goal overview and choose Resume restored queue. Busy sessions and missing agents leave requests queued. A failed handoff offers Retry assignment. Existing repeat-assignment safeguards still apply.

Within a goal, urgent requests are considered first and background requests last. Project and per-agent limits count running work and apply to automatic starts. Both default to zero (unlimited). They leave existing sessions and manual starts alone. The overview keeps the last 100 scheduling decisions for the session.

Graph arrows point from prerequisites to dependent tasks. Before launch, check for shared working copies and known file overlaps from journals. Future edits cannot be predicted. Cost by agent and model uses configured USD rates and reports unpriced records separately. Team settings include development, review, bug fixing and release preparation templates.

## Development

AI Studio is under active development. The [roadmap](docs/ROADMAP.md) tracks implementation and testing. Parallel worktrees and call transcription still need wider live testing. A full security review is pending.

Requires macOS 26 and Xcode 26 or newer.

```sh
bash scripts/test-studiokit.sh
bash scripts/build.sh
STUDIO_SCHEME=AIStudioCode bash scripts/build.sh
```

[Build, checks and release guide](docs/DEVELOPMENT.md) · [Screen map](docs/SCREENS.md) · [Product plan in Russian](docs/AI_STUDIO_PRODUCT_PLAN_RU.md) · [Apache 2.0](LICENSE)
