# GSD — Get Stuff Done

A **privacy-first, offline-first Eisenhower-matrix task manager** for iPhone, iPad, and Mac — a native SwiftUI rebuild of the [GSD web app](https://gsdtaskmanager.com/).

Every task is framed on two axes — *urgent* and *important* — and sorted into one of four quadrants (**do first · schedule · delegate · eliminate**), so the app answers one question well: *what do I work on next?*

<p align="center">
  <img src="screenshots/appstore/01-matrix.png" alt="GSD Eisenhower matrix" width="280">
</p>

## Principles

- **Privacy is the product, not a setting.** All data lives on-device. The app is fully usable with **no account and no network** — cloud sync is strictly optional and opt-in.
- **Depth under a calm surface.** The 2×2 grid stays simple; recurrence, dependencies, time tracking, analytics, and sync live one layer down.
- **Native, not ported.** Built around iOS idioms — swipe actions, context menus, drag-and-drop, widgets, App Intents, `NavigationSplitView` — with iPhone and iPad as co-equal targets.

## Features

One-line capture shorthand (`!`, `!!`, `*`, `#tag`, links), recurrence, subtasks, dependency graphs, time tracking, snooze, archive, smart views, search, a ⌘K command palette, an analytics dashboard, import/export, and local notifications. It also has due times with all-day reminders, Complete and Snooze buttons on reminders, due-date escalation with one-tap Mark urgent, a 30-day Trash, and multi-select bulk edits. Native surfaces a web view can't deliver include a Home Screen and desktop **Today's Focus widget** (small, medium, large), **App Intents / Siri / Shortcuts**, a **Share Extension**, and **Spotlight**. Optional bidirectional sync runs against a [PocketBase](https://pocketbase.io/) backend, shared with the web app.

Saved keeps reading, ideas and reference outside the matrix, with short notes,
reviewed return to a quadrant, and optional sync with the web app. Find it in
Browse on iPhone or Library on iPad and Mac. See [the implementation evidence](docs/2026-10-26-saved-ios.md).

## Architecture

All testable logic lives in a layered Swift package (`GSDKit/`); the app and its two extensions are thin SwiftUI/host shells on top. The dependency direction is enforced by the package manifests:

| Module | Responsibility | Depends on |
|---|---|---|
| **`GSDModel`** | Pure domain — `Task`, `Quadrant`, capture parser, recurrence, dependency graph, filtering, validation, analytics, import/export | _nothing_ |
| **`GSDStore`** | [GRDB](https://github.com/groue/GRDB.swift) persistence — `AppDatabase` + migrations, repositories over `ValueObservation`, the `@Observable TaskStore` (single mutation path) | GSDModel + GRDB |
| **`GSDWire`** | GRDB-free PocketBase wire layer: the request core, task record and mapper, JWT, `GSD-E2EE-v1` CryptoKit/CommonCrypto primitives, App-Group E2EE Keychain, a one-shot task push and the shared session token, so the Share Extension can push a task (plaintext or encrypted) without the store | GSDModel only |
| **`GSDSync`** | Foundation-only PocketBase REST + SSE sync — a pure dual-mode `actor SyncEngine` (plaintext + `GSD-E2EE-v1` encrypted pull / push / last-write-wins), `E2EEVaultManager` (migration, DEK rotation, passphrase/recovery management), OAuth2-PKCE auth | GSDModel + GSDStore + GSDWire |
| **`GSDSnapshot`** | GRDB-free app↔extension contract — `WidgetSnapshot`, Share-Extension outbox, `gsd://` deep links | GSDModel only |

The **app** (`App/`) is SwiftUI organized by feature folder. **Extensions** (`Widgets/`, `ShareExtension/`) are GRDB-free and talk to the app through `GSDSnapshot` + a shared App Group.

```
GSDKit/   Swift package — all testable logic (model, store, wire, sync, snapshot)
App/      SwiftUI app, organized by feature (Matrix, Editor, Browse, Dashboard, Sync, …)
Widgets/  WidgetKit extension
ShareExtension/  Share-sheet target
docs/     Per-phase specs and implementation plans
```

## Building

The Xcode project is **generated** from `project.yml` with [XcodeGen](https://github.com/yonaskolb/XcodeGen) — never hand-edit `GSD.xcodeproj` or `App/Info.plist`.

```bash
# Fast feedback loop — pure logic, no simulator, no backend (sub-second):
cd GSDKit && swift test

# Generate the Xcode project, then build for a simulator:
xcodegen generate
xcodebuild -project GSD.xcodeproj -scheme GSD \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' build
```

The app also ships on iPad and Mac Catalyst — build all three before considering UI work done (see [`CLAUDE.md`](CLAUDE.md) for the iPad and Catalyst destinations).

**Requirements:** Xcode 27 (the iOS 27 SDK; the deployment floor stays iOS 26.0), Swift language mode 6 (strict concurrency on), and `xcodegen` on your `PATH`.

## Project layout & conventions

- **`PRODUCT.md`** — product purpose, brand, and design principles.
- **`spec.md`** — the full behavior specification (the authority).
- **`coding-standards.md`** — the full coding reference; **`CLAUDE.md`** covers only what's project-specific.
- **`docs/specs/`** and **`docs/superpowers/plans/`** — per-phase specs and implementation plans.

## License

[MIT](LICENSE) © 2026 Vinny Carpenter
