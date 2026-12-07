# AI Studio

An open, model-agnostic AI assistant for macOS. Own repository (github.com/ai-da-tech/ai-studio), checked out at `ai-da/ai-studio` next to `ai-editor`. Current state and next steps: PLAN.md (start here). Plan and architecture: docs/ROADMAP.md — keep its checkboxes current.

## Rules

- macOS only (26+). Never add cross-platform layers; prefer Apple frameworks (App Intents, EventKit, Speech, ScreenCaptureKit, Foundation Models) where they fit.
- Swift 6 with complete strict concurrency. No warnings.
- Core logic goes into `Packages/StudioKit` (testable without the app); `App/` holds UI and AppKit glue only.
- The app icon is the ai-da brand book's icon as it is (`../brand/icon-1024.png`); after it changes run `bash scripts/render-icons.sh` and commit the PNGs.
- New modules (Providers, MCPKit, Sensors, Store) are added to `Packages/StudioKit/Package.swift` when their stage starts.
- Third-party dependencies only by decision: MCP Swift SDK, GRDB, CodeEditSourceEditor (CodeEdit's editor, with tree-sitter and its languages), SwiftTerm (the terminal emulator inside AI Studio), tree-sitter-vue (its parser in `Packages/StudioKit/Sources/TreeSitterVue`) and swagger-ui-dist (bundled in `App/SwaggerUI`, updated by `scripts/update-swagger-ui.sh`) are approved. No Node.js (the user's call, 2026-12-07): databases are spoken natively in `Databases`, and MCP servers AI Studio needs are built in (`AIStudio mcp <name>`, `StudioServers`).
- Every tool declares a risk (`read` / `write` / `external`); anything above `read` goes through the permission gate.
- UI strings are English keys with Russian translations in string catalogs.
- Code reused from Siri+ (`../siri+`) is ported, not linked.

## Commands

```sh
swift test --package-path Packages/StudioKit   # core tests
bash scripts/build.sh                         # Debug app → build/Build/Products/Debug/AIStudio.app
```

The Xcode project uses synchronized folders: files added under `App/` join the target without editing the project.
