# Nimb

An open AI assistant for macOS that works with any model.

Nimb lives on your Mac — in the Dock, the menu bar and a ⌃⌥Space panel — and does more than chat. Agents use tools and MCP servers, watch what happens (a call starts, new commits land, a calendar event begins) and act on it: hints during a call, a review of fresh code, a summary at the end of the day. You choose the model for each job: Claude, GPT, DeepSeek, a local server, or the model built into macOS.

> **Status:** early development, stage 0 of the [roadmap](docs/ROADMAP.md). Nimb grows out of [Siri+](https://github.com/rtmo0/siri-plus), whose call assistant becomes one of Nimb's agents.

## Principles

- **macOS only.** Native Swift and SwiftUI, Liquid Glass, Siri, Shortcuts, Focus, Calendar and Spotlight wherever they help.
- **Any model.** No provider is privileged; each agent has its own.
- **Open.** Apache-2.0, no hosted backend, your data stays on your Mac unless a model you chose needs it.
- **Asks before it acts.** Every tool has a risk level; anything that writes or reaches other people needs your approval.

## Build

Requires macOS 26 and Xcode 26 or newer.

```sh
swift test --package-path Packages/NimbKit   # core tests
bash scripts/build.sh                         # Debug app in build/
open build/Build/Products/Debug/Nimb.app
```

Or open `Nimb.xcodeproj` and run the **Nimb** scheme.

macOS forgets microphone and screen-recording permissions when an app's signature changes, and ad-hoc signatures change with every build. Run `bash scripts/make-signing-identity.sh` once to create a stable local certificate that `scripts/build.sh` then uses.

## Layout

```
App/                  the macOS app: windows, panels, menu bar
Config/               Info.plist and entitlements
Packages/NimbKit/     the core, built and tested without the app
  Sources/AgentKit/   agent runtime, tools, permissions, model protocol
  Sources/NimbArt/    app icons drawn in SwiftUI (bash scripts/render-icons.sh redraws the icon set)
docs/                 roadmap and design notes
scripts/              build, signing
```

## License

[Apache License 2.0](LICENSE)
