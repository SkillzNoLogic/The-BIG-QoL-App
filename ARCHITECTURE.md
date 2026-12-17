# Architecture

`App` (menu bar item, settings window, onboarding) → five feature modules → `QoLCore`. Modules never import each other.

| Package | Owns |
|---|---|
| QoLCore | `Feature`, `FeatureRegistry`, `QoLCommand`, `NotchWidget`, `EventHub`, `HotkeyCenter`, `Permissions`, `Shell`, `SafeFiles`, `Setting`, `Keychain`, `HTTP`, UI blocks |
| InputKit | Input and gestures, audio, capture |
| DeskKit | Windows, displays, power, Dock and menu bar |
| CareKit | Cleanup, uninstaller, startup items, system tweaks, monitoring |
| NotchKit | The notch shell and its own widgets |
| FlowKit | Launcher, clipboard, productivity, AI, integrations |

Modules talk through the registry: a feature exposes `commands` (launcher, menu bar, hotkeys, gestures, `qol://run/<id>`, MCP) and `notchWidgets` (drawn by the notch).

## Rules for features

1. Subclass `Feature`. `start()`/`stop()` are symmetrical; a feature that is off costs nothing (no timers, taps, observers, windows).
2. Feature ids are kebab-case, command ids are `<feature-id>.<verb>`, settings keys are `<feature-id>.<name>`.
3. Keyboard/mouse interception only through `EventHub`. Handlers are fast; synthetic events carry `EventHub.syntheticTag`.
4. Remove files only through `SafeFiles.trash`. There is no permanent delete. Anything destructive shows exactly what it will do and goes through `confirm(...)`.
5. Subprocess arguments are arrays. Root only through `Shell.runAsAdmin`, only in response to a click.
6. No fakes. If macOS does not permit something, do the best real alternative and say so in `limitations`. Never show invented data. Errors reach the user.
7. Nothing blocks the main thread (disk scans, subprocesses, network, DDC).
8. Private API: resolve with `dlopen`/`dlsym`, guard every symbol, mark the feature `.experimental`, degrade gracefully.
9. Secrets live in `Keychain`. Network requests happen only for features the user turned on, and the summary says which service is contacted.
10. System settings a feature changes are recorded and restored by `stop()` or an explicit Revert.
11. Off by default unless harmless and expected.
12. Original code only: other apps are inspiration, never a source of copied code or artwork.
