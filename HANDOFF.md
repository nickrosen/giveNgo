# giveNgo handoff

_Written 2026-12-22 at the end of a Claude chat session, for picking up in Claude Code._

## What this is

giveNgo is a macOS assistant you chat with. Tag an app with `@` and it reads the app's accessibility tree, clicks and types, and checks the result. It's a fork of [Third Hand](https://github.com/shhivv/third-hand) by Shiv Shanmugam (MIT; keep `LICENSE` as is). The original author has moved on (its README called it a proof of concept), so this fork is ours to change freely.

The goal behind it: a fast, Skydive-style computer-use app for the Mac. Native Swift was chosen over Rust, because the heavy work happens in Apple frameworks and Rust only adds binding friction. giveNgo is accessibility-first: screen text is read locally with Apple Vision when needed, and screenshots are never sent to a model.

## Repo

- `origin` → `github.com/nickrosen/giveNgo` (branch `main`); `upstream` → `shhivv/third-hand`.
- Swift package, macOS 14+. Modules (see `Package.swift`):
  - `GiveNgo`: the app (chat UI, task runner, planner and Decisions clients, settings).
  - `HostKit`, `MacSystem`, `MacAX`, `MacInput`, `MacDisplay`, `MacScripting`, `MacData`, `HostEngine`, `MCP`, `HostServer`, `givengo-host`: a Swift "action host", a port of arc-cua served over MCP on a local socket for outside planners. **The chat task runner doesn't use it yet.**
- Bundle ID `com.givengo.app`; the runnable app is `giveNgo.app` at the repo root.
- **Read `AGENTS.md` first.** It has the signing and macOS-permission rules.

## How a task runs

1. **Planner.** `CodexClient` calls the OpenAI Responses API (`gpt-6-sol`, streamed). It plans the whole task as steps that name controls by their on-screen label, and is asked again only after a step fails.
2. **Grounding.** An exact or containment label match is tried first. If that's ambiguous, `DecisionsClient` asks the OpenAI Decisions API (`gpt-6-luna`) to pick among candidate controls: one `choice` question with up to 255 options, the last one `__none__`.
3. **Driver.** `ArcDriver` runs arc-cua (Python, bundled with its own runtime via `uv`; see `Scripts/bundle-arc-cua.sh`) as a child process over MCP. Background input uses private SkyLight APIs. Chromium and Electron apps can go through `CDPClient` instead.
4. **Ultrafast loop** (experiment, off by default; `defaults write com.givengo.app Ultrafast -bool YES`): one Decisions request per screen picks the next operation and its target.

## Credentials

- One OpenAI API key, entered in Settings and stored in the Keychain (service `com.givengo.openai`, account `api-key`). It pays for both the planner and Decisions. Sign in with ChatGPT has been removed.
- The action host refuses to read any Keychain item whose service starts with `com.givengo.`, so planners can't get the key.

## Build, test, logs

```sh
./rebuild.sh   # build, sign with the pinned identity, install the repo-root giveNgo.app
swift test     # makes no live API calls
```

- Logs: `~/Desktop/givengo.log` and `~/Library/Logs/giveNgo arc-cua.log`.
- Settings via `defaults write com.givengo.app <key> …`: `CodexModel`, `CodexEffort`, `DecisionsModel`, `ArcDriver`, `ArcPackage`, `ArcSettle`, `Ultrafast`, `DebugGrounding`.

## Current state (2026-12-22)

- Committed and pushed: `init` (545c071), the Third Hand → giveNgo rename.
- **Uncommitted in the working tree (19 files), and never compiled:**
  - **Jev (TypeSafe) → OpenAI Decisions API.** `JevClient.swift` became `DecisionsClient.swift` and `JevTests.swift` became `DecisionsTests.swift`. Requests send `input` (one `input_json` part) plus a `questions` array. Answers are read by question name, and a refused question counts as unanswered.
  - **Sign in with ChatGPT removed.** `CodexAuth.swift` is deleted, `CodexClient` takes `apiKey:`, and setup is complete once Accessibility is on and the key is saved. Error messages now point at the key, billing and model access.
  - Run metrics renamed from `jev_*` to `decisions_*`.

## Next steps

1. Run `swift test && ./rebuild.sh` and fix any compile errors. The changes were written without a Swift toolchain. Then commit and push.
2. Check live with a real key. At startup the log says whether the key can use `gpt-6-sol`, and a rejected Decisions call logs `Decisions error HTTP …`. The Decisions request format was written from OpenAI's docs, so check it against a real response.
3. Decide on the driver: keep the Python arc-cua, or wire the Swift action host into the chat runner and drop the bundled Python runtime. `Benchmarks/arc_parity.py` measures how close the Swift port is.
4. Icon-only interfaces fail today. Idea: when grounding finds no match, send a cropped screenshot with the candidates to Decisions (`input_image`).
5. Keep in mind: the private SkyLight APIs are fine for direct (Developer ID) distribution, but they rule out the Mac App Store and can break with macOS updates.

## Old name kept on purpose

- `LICENSE` (the MIT notice) and the README's credit line.
- The OCR test sample text `"Third Hand 42"` (`OCRWarmUp.swift`, `OCRTests.swift`) and two test paths `/tmp/third hand/…`. These are test data, and changing them changes what the tests check.
- `DecisionsClient.swift` credits browser-use/jev-ultrafast for its operation rules.
