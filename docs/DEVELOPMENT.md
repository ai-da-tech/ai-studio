# Building AI Studio and AI Studio Code

[English overview](../README.md) · [Русская версия](../README.ru.md)

Run these commands at the repository root.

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

## Integration checks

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

## Release and signing

Run `bash scripts/publish-release.sh <version>` from a clean, pushed main branch. It builds and signs both apps and publishes each DMG and update archive with its checksums. AI Studio releases live in [ai-da-tech/ai-studio](https://github.com/ai-da-tech/ai-studio/releases). AI Studio Code releases live in [ai-da-tech/editor](https://github.com/ai-da-tech/editor/releases). To build disk images locally, use `bash scripts/make-dmg.sh <version> [folder]`.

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
  Sources/AgentClients/   external coding agents and protocol adapters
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
