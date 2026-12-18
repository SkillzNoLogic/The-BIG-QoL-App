# Testing guide

Thank you for testing The BIG QoL App. Automated tests pass for every feature, but most features have **never been tried on a real Mac by a person**. That is what you are here for: finding what breaks with real hardware, real apps and real habits.

This guide covers beta 3 and later.

---

## 1. Before you start

**You need**
- A Mac with Apple silicon on macOS 15 or later.
- About an hour per area you take on. You don't have to test everything; pick areas from [section 5](#5-feature-checklists) and say which ones in your report.
- Ideally: an external monitor, a mouse with a scroll wheel and side buttons, Bluetooth headphones, and a second Mac or phone with [LocalSend](https://localsend.org). Note what you have in your report.

**Install**
1. Download the newest `.dmg` (or `.zip`) from [Releases](https://github.com/SkillzNoLogic/The-BIG-QoL-App/releases) and check it against the `.sha256` file next to it: `shasum -a 256 ~/Downloads/The-BIG-QoL-App-*.dmg`
2. Open the disk image and drag **The BIG QoL App** onto **Applications** (or unzip the zip and drag the app there).
3. Open it. macOS blocks it the first time because the build is not notarized. Go to **System Settings → Privacy & Security** and click **Open Anyway**.
4. The first window lets you pick features. Leave everything off for now; you will turn features on one at a time.

**Write down** your Mac model, macOS version (` → About This Mac`), the app version (menu bar icon → About), and which other utilities you run. Apps that do similar things can fight with this one: Rectangle, Magnet, BetterTouchTool, Karabiner-Elements, Mos, SteerMouse, LinearMouse, Bartender, Ice, DockDoor, AltTab, Raycast, Alfred, Maccy, Paste, CleanShot, Amphetamine, MonitorControl, BetterDisplay, Lunar, boringNotch, Atoll, NotchNook, Droppy, Macs Fan Control and similar. If you hit a problem, try again with the other app quit before reporting it.

---

## 2. Safety rules

Some features change files and system settings. Follow these rules:

1. **Back up first.** Have a recent Time Machine backup before testing anything under *Cleanup*, *Uninstaller*, *Messaging Downloads* or *Homebrew*.
2. **Use throwaway data.** Make a test folder with copies of files, install a small app you don't need (for example a free utility from the web) to test the uninstaller, and use test messages in messaging apps.
3. **Nothing should ever be deleted permanently.** Every removal must go to the Trash and must show you exactly what will happen first. The one documented exception is uninstalling with Homebrew, where Homebrew deletes the files itself and the app warns you. **If anything disappears without going to the Trash, stop and report it as critical.**
4. **Password prompts** appear for lid-closed mode, Gatekeeper and fan control. Only enter your password when you clicked something that clearly needs it. A password prompt that appears by itself is a bug.
5. **Lid-closed mode on battery** and **fan control** can make the Mac hot. Test them on a hard surface, never in a bag, and keep an eye on it.
6. **Gatekeeper:** if you test turning it off, turn it back on afterwards (see [section 7](#7-getting-back-to-normal)).
7. If something goes badly wrong, **quit the app** (menu bar icon → Quit). Quitting must undo every system change the app made. If it doesn't, that is a bug; [section 7](#7-getting-back-to-normal) shows how to undo things by hand.

---

## 3. The checks to do for every feature

For each feature you test, go through this list. Most bugs hide in steps 3–8, not step 2.

1. **Turn it on** in its settings page. Does it ask for the permission it needs, and does it explain why? Does it say clearly when a permission is missing?
2. **Does it do what its description says?** Read the description and the "limitations" text on its page, then try it.
3. **Change each setting** on its page and check the change takes effect without restarting.
4. **Turn it off.** Everything it changed must go back to how it was: system settings, window positions, brightness, scrolling, Dock, menu bar.
5. **Quit and reopen the app.** Your settings must still be there, and the feature must come back on.
6. **Deny the permission** (System Settings → Privacy & Security) and try again. It must say what is wrong, never crash or do nothing silently.
7. **Sleep and wake** the Mac, and if you can, **unplug and replug** the external display or headphones while it is on.
8. **Look at Activity Monitor** for a minute while the feature is on and idle. CPU should be near 0%. Note anything above 5% for long.
9. **Try the command** in the launcher (`⌥Space`, type the feature's name) if it has commands, and any shortcut you give it.
10. **Note anything confusing**: unclear wording, buttons that don't look clickable, text cut off, wrong in dark or light mode.

---

## 4. Reporting

Report each problem as its own [GitHub issue](https://github.com/SkillzNoLogic/The-BIG-QoL-App/issues/new/choose) using the **Bug report** form. Tick off each feature you test on the shared checklist at **https://qol-tester-checklist.vercel.app**: pick the version, set Pass, Fail or Blocked, and add a note. You need the tester code from the app's owner. Every change is kept in its history. When you finish an area, you can also file one **Test report** issue.

A good bug report has:
- **Steps** to make it happen, starting from the app open.
- **What you expected** and **what happened**.
- **How often**: every time, sometimes, once.
- **Your setup**: Mac, macOS, app version, displays and devices connected, other utilities running.
- **A screenshot or short recording** for anything visual.
- **Logs**, for anything that isn't purely visual. Run this in Terminal right after the problem, then attach `bigqol-log.txt`:
  ```
  log show --predicate 'subsystem == "com.skillznologic.bigqol"' --last 30m --info > ~/Desktop/bigqol-log.txt
  ```
- **Crash reports**, if the app crashed: attach the newest file starting with `BigQoL` from `~/Library/Logs/DiagnosticReports`.

**Before attaching logs or screenshots**, check them for anything private (names, messages, file names, tokens). The app's logs should never contain passwords, API keys or clipboard contents; if you find any, report that as a critical privacy bug.

**Severity**
| Level | Meaning | Examples |
|---|---|---|
| Critical | Data loss, security, privacy or a stuck system | File deleted without the Trash; keyboard or mouse stops working; fans stay forced after quitting; password prompt by itself |
| High | A feature doesn't work or crashes the app | Crash; feature has no effect; setting not undone when turned off |
| Medium | Works, but wrong in some cases | Wrong display; breaks after sleep; high CPU |
| Low | Cosmetic or wording | Text cut off; typo; awkward layout |

---

## 5. Feature checklists

Priority: **P1** = depends on real hardware or changes the system; test these first. **P2** = important. **P3** = quick check is enough.

### Input & gestures
| Feature | Priority | What to check |
|---|---|---|
| Scroll Reverser | P1 | Mouse and trackpad directions set separately. Linear scrolling: every wheel notch moves the same amount however fast you spin. Hold the chosen key: the wheel scrolls sideways. Trackpad unaffected by mouse settings. |
| Smooth Scrolling | P1 | Smooth glide with a notched wheel in Safari, Finder, Xcode/VS Code, a terminal. No stutter, no runaway scrolling. Turning it off returns to normal. |
| Trackpad Gestures | P1 | 3/4/5-finger taps, swipes and pinches run their action. They don't trigger during normal two-finger scrolling or typing. |
| Edge Gestures | P1 | Slide one finger along the top edge (brightness) and right edge (volume). Normal use near the edges doesn't trigger them. |
| Mouse Gestures | P2 | Hold right button, draw a direction, action runs. A normal right click still opens the context menu. |
| Mouse Buttons | P1 | Back/forward side buttons in Finder, Safari, Chrome. Assigned actions run. |
| Middle Click | P2 | Three-finger click/tap gives a middle click (open link in new tab). |
| Apps to Leave Alone | P2 | Add an app; mouse features stop affecting it (front app, app under pointer, or either, as set). |
| Click Filter | P1 | If you have a mouse that double-clicks by itself, does it stop? Normal fast double- and triple-clicks must still work. |
| Key Debounce | P2 | Fast deliberate typing of double letters ("committee", "bookkeeper") must not lose letters. Held keys still repeat. |
| Hot Corners | P2 | Action runs after resting in a corner; not when passing through. |
| App Hotkeys | P2 | Shortcuts open the right app/file/link. Clashes with existing shortcuts are reported. |
| Hyper Key | P1 | Holding Caps Lock acts as ⌃⌥⇧⌘ in shortcuts; tapping does the tap action (Escape by default). Excluded apps get normal Caps Lock behaviour. Caps Lock light doesn't get stuck. |
| No Mouse Acceleration | P2 | Pointer feels linear; turning off restores your previous setting. |
| Cursor Highlight, Magnifier, Show Keys | P3 | Visible on every display, follow correctly, don't block clicks. Show Keys never shows what you type into password fields. |
| Keyboard Sounds | P3 | Sound plays with no noticeable delay. |
| Cleaning Mode | P1 | Keyboard and trackpad are locked; the documented way out works. **Make sure you can always get out.** |
| Quick Menu, Auto Clicker, Stay Active | P3 | Do what they say; Auto Clicker stops reliably. |
| Music App Blocker | P2 | Press Play with Music closed: Music opens then quits (optionally plays in Spotify). Opening Music yourself from Dock/Spotlight: it stays open. |

### Audio
| Feature | Priority | What to check |
|---|---|---|
| App Volume | P1 | Play sound from 3+ apps (browser, Music/Spotify, a video call app). Each slider changes only that app. Mute per app. Boost to 200%: louder, no crackling or distortion. Pin and reorder apps. Per-app output device. Survives switching outputs and sleep. Quitting the app returns sound to normal. |
| Audio Switcher | P1 | Switch outputs/inputs with the shortcut. Favourite devices take over when they connect. Headphone guard: disconnect headphones while playing; the speakers must not blast at full volume. |
| Mute Microphone | P1 | One shortcut mutes every mic; the indicator shows it. Verify in a call app (FaceTime, Zoom, Meet) that the other side can't hear you. If a mic can't be confirmed muted, a warning names it. |
| Dynamic Sound | P3 | Quiet and loud parts even out; no distortion. |

### Capture
| Feature | Priority | What to check |
|---|---|---|
| Instant Screenshots | P2 | ⇧⌘3 and ⇧⌘4 save straight to the folder, no floating thumbnail. |
| Screenshots | P1 | Area, window and full screen on each display; correct on Retina and non-Retina displays. Copy, save, pin, drag out. |
| Screenshot editor | P1 | Every tool (arrows, shapes, text, steps, highlighter, crop, redact, blur), undo/redo, backgrounds, watermark. Saved image is full resolution. Redacted areas are truly unreadable in the saved file. |
| Capture picker | P2 | One shortcut; switching between screenshot, record, text, QR and colour works. |
| Screen Recorder | P1 | Record screen, window and area, with and without system audio and microphone. File plays in QuickTime, sound in sync. Pause/stop. Stops cleanly if you quit the app mid-recording. GIF export. System audio and mic are separate tracks. |
| Recording editor | P1 | Trim, cut a middle part, automatic zoom, blur over time, export MP4 and GIF. Export can be cancelled. |
| Grab Text | P2 | Text from screen in several languages; QR codes and barcodes. |
| Colour Picker, Pixel Ruler | P3 | Correct values on each display. |

### Windows
| Feature | Priority | What to check |
|---|---|---|
| Window Snapping | P1 | Halves, thirds, quarters by shortcut and by dragging to edges, on each display and across displays. Works with Safari, Finder, Chrome, Electron apps (Slack, VS Code), Terminal. |
| Grab Windows Anywhere | P2 | Modifier+drag moves, right-drag resizes; normal clicks unaffected. |
| Window Switcher | P2 | Shows every window incl. other Spaces and minimised; search; previews correct. |
| Dock Previews | P2 | Hover a Dock icon: windows appear; click, close work. (Conflicts with DockDoor; quit DockDoor first.) |
| Red Button Quits | P1 | Closing the last window quits the app. Must **not** quit when other windows (incl. on other Spaces or minimised) remain. |
| Green button fills screen | P1 | Click fills the screen without a new Space; click again restores; Option-click behaves as macOS normally does. |
| Fixed Space Order | P2 | Spaces stay in order. Turning off restores your previous "Automatically rearrange Spaces" setting. Dock restarts once (expected). |
| Dock Click Actions | P2 | Clicking the Dock icon of the front app minimises/hides/cycles. Clicking another app's icon behaves normally. |
| Quit/Close Protection | P1 | ⌘Q needs a hold/double press/⌥ as set. ⇧⌘Q (log out) and ⌃⌘Q (lock) unaffected. Excluded apps quit normally. |
| Focus Guard | P2 | In a full-screen app, other apps can't pull you out; you are told which one tried. |
| Window Layouts | P2 | Save, then restore after moving windows and after reopening apps. |
| Pin Window on Top, Tile All, Tidy, Focus Follows Mouse, Hide Idle Apps | P2 | Do what they say; Focus Follows Mouse doesn't steal focus while typing in menus or popovers. |
| Borderless Window | P2 | Fills the display with title bar hidden; restores fully when undone. |
| Radial Menu | P2 | Opens at the pointer on each display; release over a slice runs it; submenus; per-app profiles; keyboard navigation; Escape closes. |

### Displays & power
| Feature | Priority | What to check |
|---|---|---|
| Display Control | P1 | On each external monitor: brightness, contrast, volume, input switching actually change the monitor. Brightness keys in full/half/quarter steps. Dimming below minimum (both methods). Custom monitor names, incl. two identical monitors. Note your monitor models, connection (USB-C, HDMI, DisplayPort, dock/hub) — results differ a lot by connection. |
| Display Modes | P1 | Lists real modes; switching works; reverts if you don't confirm. |
| Stay Awake | P1 | Timer; while an app runs; while charging; while an external display is connected. **Lid-closed on battery**: Mac stays awake with lid closed; sleep is back to normal after stopping, after the timer, and after quitting. Check with `pmset -g \| grep SleepDisabled` (should be 0 after). |
| Video After Wake Fix | P1 | Play a video, close the lid, reopen: video resumes with sound, no frozen picture. |
| Run Shortcuts on Sleep/Wake | P3 | Shortcut runs on each event. |
| Night Tint, Brightness per App, XDR Brightness, Text Clarity | P2 | Effects apply and fully undo. XDR only on XDR displays; never stuck too bright. |
| Turn Off a Display | P1 | Display disconnects in software and comes back. **Always make sure you can bring it back.** |
| Bluetooth off during sleep | P2 | Bluetooth off while asleep, back on after wake. If you turned Bluetooth off yourself, it stays off. |

### Notch
| Feature | Priority | What to check |
|---|---|---|
| Notch | P1 | Opens on hover at the top centre of every display, incl. Macs without a notch. Doesn't open by accident when using menus. Doesn't cover full-screen apps. Widget order per display; folders. |
| Now Playing, Lyrics, Floating Player | P1 | Works with Music, Spotify, a browser (YouTube). Controls work. Lyrics in sync. Floating Player pops out, remembers position, Up Next for Music. |
| Volume & Brightness HUD | P1 | Replaces the system HUD for volume, brightness and mic changes. |
| File Shelf, Floating Basket | P1 | Drop files on the notch, drag them out to Finder/Mail/Messages, AirDrop, zip. Basket appears when you shake a file drag; not during normal drags. |
| Headphones pop-up | P2 | Connect AirPods/headphones: name and real battery levels (or none shown, never made up). |
| Calendar, Reminders, Meeting Controls | P2 | Real events; join button opens the call; meeting controls appear during calls. |
| Notifications in the Notch | P2 | Notifications repeat in the notch. |
| Timers, Pomodoro, Breathing, Break Reminders, Weather, Stocks, Camera Mirror, Teleprompter, Pet, Quick Note, Terminal, Countdowns, World Clock, Year Progress, Quick Launch, Quick Toggles, Edge Glow, Charging Animation | P3 | Each shows correct data and its buttons work. Camera light goes off when the mirror closes. |

### Launcher & productivity
| Feature | Priority | What to check |
|---|---|---|
| Launcher | P1 | `⌥Space` opens it on the active display. Finds apps, files, settings, commands, open windows, the front app's menu commands. Calculator and conversions correct. Destructive commands ask first. |
| Script Commands | P3 | Scripts from the folder appear and run. |
| Clipboard History | P1 | Text, images, files. Passwords from password managers are **not** saved. Pinning, search, paste. Auto-clear after delay/sleep/lock. |
| Paste Image as File | P2 | Copy an image, then in Finder use the command (or ⌘V if enabled): PNG appears; never overwrites. |
| Clean URL | P2 | Tracking parameters removed from links you copy (manual and automatic); normal links unchanged. |
| Finder Shortcuts | P2 | ⌘X then ⌘V moves files; F2 renames. Typing in a rename field or search field is unaffected. |
| Snippets, Paste as Plain Text, Text Tools, Emoji, Translate, Dictionary | P2 | Work in native apps, browsers and Electron apps. |
| Quick Notes | P2 | Tabs, Markdown preview, export to .md/.txt/.pdf; notes survive quitting. |
| Bookmarks, Focus Session, Habits, Time Tracker, Background Remover | P3 | Do what they say. |
| Media Tools | P2 | Compress/convert/trim video, GIF, batch image conversion, watermark, shrink, zip, extract text. Originals untouched; outputs never overwrite. |

### AI & integrations
Use test accounts or keys with a spending limit. Never paste a key into an issue.

| Feature | Priority | What to check |
|---|---|---|
| AI Chat, AI Text Actions, AI Agent | P2 | Each provider you have (Claude, OpenRouter, Ollama/LM Studio, Apple on-device). Errors (bad key, no network) explained. The agent asks before anything risky. |
| Coding Agents, AI Usage | P2 | Running Claude Code, Codex, Copilot CLI, Cursor, OpenCode sessions show up; finish notice. |
| Dictation | P2 | Dictate into several apps; transcribe a file. |
| MCP | P2 | Add the app as an MCP server in Claude Desktop/Claude Code; commands run; destructive ones are never offered. |
| Quick AirDrop, LocalSend | P1 | Send and receive with real devices. |
| Obsidian, Things, Reminders, Plane, Linear, GitHub, Xcode Builds, Sales | P3 | With your own accounts, if you have them. |

### Cleanup & system
**Back up first and use throwaway data** (see section 2).

| Feature | Priority | What to check |
|---|---|---|
| System Cleaner | P1 | Everything listed before removal; all goes to the Trash; apps still work afterwards (especially the browser, Xcode, Slack). |
| App Uninstaller | P1 | Uninstall a throwaway app: its leftovers are found; nothing belonging to other apps is listed. |
| Installer Cleanup / install from disk image | P1 | Open a .dmg containing an app: install offer; app copied; image ejected; .dmg trashed only when ticked. `.bigqol-no-install` in a folder stops the offer. |
| Large/Old Files, Duplicates, Disk Map, Tidy Downloads, Empty Folders, Trash Reminder, Clear Recent Items | P2 | Correct results; previews before acting; duplicates always keep one copy. |
| Messaging Downloads | P2 | Finds files for messaging apps you use; filters; move to folder can be undone; Signal/Messages are never moved. |
| Apple Intelligence & Siri, Memory & Swap | P2 | Sizes and causes look right. |
| Quit Apps | P2 | Quit one, all, all but front; Finder and this app never quit; force quit only after asking. |
| Homebrew | P2 | (Needs Homebrew.) Search, install, uninstall a tiny formula like `cowsay`; updates. |
| Startup Manager | P2 | Lists login items/agents correctly; toggling works and is reversible. |
| Gatekeeper | P1 | Shows the real state; unblocking one app works; turning off shows the big warning and needs confirmation in System Settings. **Turn it back on afterwards.** |
| Smoother macOS, Finder Tweaks, Hidden Settings, Dock Tweaks | P2 | Each switch takes effect and is undone when turned off. |
| Menu Bar Organizer, Dock Widgets, Quick Bar, Fold Animation | P3 | Do what they say. Menu Bar Organizer may not work on macOS 26+; tell us what happens. |
| System Monitor | P2 | Values match Activity Monitor; menu bar readouts; alerts fire at thresholds and don't repeat constantly. |
| Fans / Fan Control | P1 | Speeds match reality. Manual and curve modes change fan speed. Fans return to automatic when you stop, quit, force-quit the app, and sleep. **Watch temperatures.** |
| Batteries, Processes, Ports, Network Tools, App Updates, Privacy Check, USB Watch, Restart Reminder, Spotlight Index, Finder Actions | P3 | Correct data; actions work. |

---

## 6. Whole-app checks

- **Onboarding:** on a fresh account (or after resetting, see below), first launch is clear and permissions are explained.
- **Idle cost:** with your usual features on, leave the app for 30 minutes. Note CPU and memory in Activity Monitor and battery impact in the Battery settings.
- **Many features at once:** turn on everything you would really use for a day. Note conflicts and slowdowns.
- **Multiple displays:** connect/disconnect displays, change arrangement and main display while features are on.
- **Sleep, lid, restart, log out:** features come back correctly; nothing stays changed after quitting.
- **Accessibility:** VoiceOver can reach the settings; text scales; works in light and dark mode and with "Reduce motion" and "Increase contrast".
- **Automation:** `open "qol://run/<command-id>"` and `open "qol://feature/<id>"` work. List every id with `"/Applications/The BIG QoL App.app/Contents/MacOS/BigQoL" --list-commands`.

---

## 7. Getting back to normal

Quitting the app should undo everything. If something stays changed:

| What | How to undo |
|---|---|
| Mac never sleeps | `sudo pmset -a disablesleep 0` |
| Spaces stay in fixed order | `defaults write com.apple.dock mru-spaces -bool true && killall Dock` |
| Display too dark or tinted | Quit the app; if needed, System Settings → Displays → Colour profile, pick the default again |
| A display is turned off | Quit the app; if still off, unplug and replug it or restart |
| Bluetooth off | Control Centre → Bluetooth |
| Fans stuck | Use Fan Control's **Uninstall Helper**, then restart the Mac. Report this as critical. |
| Gatekeeper off | `sudo spctl --global-enable` |
| Keyboard or trackpad unresponsive | Press the power button briefly or close and reopen the lid; use another keyboard/mouse; force-quit the app with ⌥⌘Esc |
| Start the app from scratch | Quit it, then: `defaults delete com.skillznologic.bigqol; rm -rf ~/Library/Application\ Support/BigQoL; tccutil reset All com.skillznologic.bigqol` |
| Files missing | Look in the Trash (Finder → Go → Trash, *Put Back*) |

---

## 8. Known limits (not bugs)

These are documented limits; please don't file them unless the behaviour differs from what's written on the feature's page:
- macOS asks for permissions again after each update, because the build isn't signed with a developer certificate yet.
- Apple Intelligence/Siri files can't be deleted (protected by macOS); swap can't be wiped directly.
- Gatekeeper must be turned off in System Settings yourself.
- Borderless windows hide the title bar rather than removing it.
- Spotify and Music's "Play Next" queue can't be read; Up Next shows the rest of the playlist.
- Bluetooth headphone buttons can't be seen by the Music App Blocker.
- Finder has no real "cut": files move when you paste.
