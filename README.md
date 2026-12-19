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

## Pick your setup

- **Models and agents.** Use a cloud API, a local model server or an on-device engine. Connect external coding agents through the Agent Client Protocol and add project tools through MCP.
- **Infrastructure.** Inspect Kubernetes workloads, container logs, databases and message queues from the project. Schedule a read-only morning check and find the result in Feed.
- **Editor.** Save selected code as a snippet, search with **⇧⌘J** and use **Tab** to move between fields. Open the **{}** menu to draft tests for a selection. Review proposed renames and quick fixes by file before applying them.

<details>
<summary><strong>Supported tools and services</strong></summary>

| Area | Examples |
| --- | --- |
| Local inference | Ollama, LM Studio, llama.cpp, mistral.rs |
| Debugging | Swift, Go, Python, JavaScript, TypeScript, Rust, C/C++, C#, Java, Kotlin, Dart and Flutter |
| Data | PostgreSQL, MySQL, MariaDB, SQL Server, ClickHouse, Redis, MongoDB |
| Operations | Docker, Kubernetes, Kafka, RabbitMQ, S3, Vault, Prometheus, Grafana, Sentry |

Language servers, debug adapters and local model engines may require separate installation. The tools available to an agent depend on the project configuration.

</details>

> [!IMPORTANT]
> Choose the agent's permissions with **⇧Tab**. **Plan** explores without changing files. **Manual** asks before edits and most commands. **Accept edits** permits file edits. **Auto** can act without asking.
>
> A remote provider receives the context sent to it, even when your repository is local. For isolation, use a sandbox and review its network rules.

## Install

Both apps run on **macOS 26 or later**, on Apple silicon and Intel. They share a local snippet library.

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

## Development

AI Studio is under active development. The [roadmap](docs/ROADMAP.md) tracks implementation and testing. Parallel worktrees and call transcription still need wider live testing. A full security review is pending.

Requires macOS 26 and Xcode 26 or newer.

```sh
swift test --package-path Packages/StudioKit
bash scripts/build.sh
STUDIO_SCHEME=AIStudioCode bash scripts/build.sh
```

[Build, checks and release guide](docs/DEVELOPMENT.md) · [Screen map](docs/SCREENS.md) · [Product plan in Russian](docs/AI_STUDIO_PRODUCT_PLAN_RU.md) · [Apache 2.0](LICENSE)
