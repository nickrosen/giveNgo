# giveNgo

> Built with the [arc-cua](https://github.com/shhivv/arc-cua) driver, which reads and controls apps in the background for giveNgo.

> giveNgo is a fork of [Third Hand](https://github.com/shhivv/third-hand) by Shiv Shanmugam.

A macOS assistant you chat with. Tag an app with **@** in a thread, like `@Spotify play something chill`, and giveNgo does it: it reads the app's accessible controls, clicks and types, and checks the result.

- **Threads** work like channels: each keeps its own history, so follow-ups ("now play the second one") work. A message without an @ uses the thread's last app.
- **@mentions** list running and installed apps; tagging one that isn't open launches it.
- **Control–Space** in any app opens a new thread with that app already tagged.
- Press **⇧↩** to run a task **in the background**: the app stays where it is, even hidden or minimized, and your pointer and front app are left alone. **↩** runs it on screen. Click **Stop** on a running task to cancel it. Tasks run one at a time.

## Build from source

You’ll need **Xcode 15 or newer**, an Apple Development or Developer ID signing certificate, [uv](https://docs.astral.sh/uv/) (the build uses it to bundle arc-cua's Python runtime into the app), and an [OpenAI API key](https://platform.openai.com/api-keys). The key pays for both planning and the Decisions API.

```sh
cd giveNgo
./rebuild.sh
open "giveNgo.app"
```

In **Settings** (the gear at the bottom of the sidebar, or ⌘,):

1. Enable **Accessibility** so giveNgo can read and control apps.
2. Enable **Screen Recording** for local text recognition when an app’s controls aren’t accessible.
3. Add your **OpenAI API key**. It’s saved in macOS Keychain.

Open giveNgo from the Dock, start a thread, and try a specific task, such as “@Spotify search for Adele.”

The app runs on macOS 14+. Apple Intelligence is not required.

## How it works

- **[arc-cua](https://github.com/shhivv/arc-cua)**'s driver reads the app's window through Accessibility and acts on it in the background, bringing minimized or hidden windows up out of sight and putting them back afterwards. It checks each action against the app as it is when the action runs, and reports when the app has finished reacting. It ships inside the app and runs locally.
- **Apple Vision** reads screen text locally when needed. Screenshots aren’t uploaded.
- **OpenAI** plans the whole task in one go as a list of simple steps (click, type, press, scroll, wait), naming each control by its on-screen label, and writes any text to enter: search terms, messages, commands. It's asked again only if a step fails. Your request, app name, screen labels and values, and step results are sent to OpenAI with your API key. Planning uses `gpt-6-sol` with no reasoning effort, and retries with low effort after a failed step; pin either with `defaults write com.givengo.app CodexModel <model>` or `CodexEffort <effort>`.
- **OpenAI's Decisions API** (`gpt-6-luna`) picks the control when a step's label is ambiguous or doesn't match exactly, choosing only among controls that fit the step. giveNgo then executes and verifies each step. The step, app name, and candidate labels and values are sent to OpenAI with your API key. Pin another model with `defaults write com.givengo.app DecisionsModel <model>`.
- giveNgo is **not offline**.

No bundled model weights, and nothing extra to install: the app carries arc-cua and its Python runtime. giveNgo never restarts the apps it controls without asking.

## Development

```sh
./rebuild.sh       # Build, sign, and update giveNgo.app
swift test         # Run tests without calling the live API
```

Always run the repository-root `giveNgo.app`. The build script keeps the same signing identity to preserve macOS permissions and retains the previous app in `.build/install.*`. Keep `.givengo-signing-identity` on your machine; it is excluded from Git. If no certificate is available, create an Apple Development certificate in Xcode before building.

Settings shows current permission status. If macOS asks you to quit and reopen after granting access, reopen this same copy.

To test a local arc-cua checkout instead of the bundled one, run `defaults write com.givengo.app ArcPackage -string 'arc-cua[macos] @ file:///path/to/arc-cua'` (uses uv); `defaults delete com.givengo.app ArcPackage` goes back to the bundled runtime.

Diagnostic logs are written to `~/Desktop/givengo.log`, and arc-cua's to `~/Library/Logs/giveNgo arc-cua.log`. They include action status, timing, and bounded API rejection messages. Review logs before sharing: service error messages can contain request details. API keys are redacted from those messages.

In terminals, the planner can write and run shell commands. giveNgo types each command once and won't enter another until the pending one is submitted. Stay nearby: commands run with your user's permissions.

## Status

An early, experimental project. Some apps expose incomplete controls; icon-only interfaces, custom editors, and complex gestures may not work. A task can stop without completing, and reported completion still needs your judgment. Stay nearby while it works.

Issues and pull requests are welcome. Please include your macOS version, the app involved, and the steps to reproduce. Don’t include API keys or private screen content.

## License

[MIT](LICENSE). Original work © 2026 Shiv Shanmugam.
