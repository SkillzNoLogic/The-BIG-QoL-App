# The BIG QoL App

Presented by Falhoo.

One native macOS app for the things macOS should do already: a useful notch, a better launcher, window snapping, real monitor controls, per-app volume, clipboard history, cleanup and a lot more. Swift and SwiftUI, no third-party dependencies, no account, no analytics.

![The notch](docs/notch.png)
![Choosing features](docs/onboarding.png)

## Install

Needs macOS 15 or later, an Apple silicon Mac and Xcode 27.

```sh
git clone https://github.com/SkillzNoLogic/The-BIG-QoL-App.git
cd The-BIG-QoL-App
scripts/build.sh
open "dist/The BIG QoL App.app"
```

Almost everything is off until you turn it on. `⌥Space` opens the launcher; hover over the top centre of the screen for the notch.

The build script signs with your own Apple Development certificate if it is valid. Without one it signs ad hoc, and macOS then asks for permissions again after every rebuild.

## How it treats your Mac

- Features only ask for the permissions they need, when you turn them on.
- Files go to the Trash, after you have seen the list. Protected folders are refused in code. Two exceptions: clipboard history deletes its own entries, and Empty Trash (through Finder, after asking) is permanent.
- Turning a feature off puts back the system settings it changed. Quick Toggles has its own Revert button instead.
- API keys are kept in the Keychain. Nothing goes online except for features that say so.
- Commands marked destructive cannot be started by links, gestures or MCP. The AI Agent can run a script only after you approve that exact script.

## What macOS does not allow

- **Deleting Siri / Apple Intelligence files:** they are protected by the system. The app measures them, helps you turn the features off and can create a removable restriction profile.
- **Deleting swap:** only using less memory shrinks it. The app shows what is using memory and helps you quit it.
- **Turning Gatekeeper off silently:** you confirm it in System Settings. Unblocking one app is offered as the safer choice.
- **Removing another app's title bar:** Borderless Window hides it behind a black strip.
- **Fan speed:** shown, not changed.

## Status

Version 1.0 is new. Logic is covered by automated tests, but many features that act on hardware or other apps have had little or no real-world use yet. Beta and Experimental features may misbehave or break with a macOS update. Please report what you find; testers, start with [TESTING.md](TESTING.md).

## Automation

- Links: `open "qol://run/stay-awake.toggle"`
- MCP: turn on the MCP feature, then add the command `"/path/to/The BIG QoL App.app/Contents/MacOS/BigQoL" --mcp` to your AI app.

## Updates

From beta 7 on, the app updates itself from this repository's releases (General → Updates). It checks shortly after opening and every six hours, and either asks or installs automatically. Every download is checked against its published SHA-256, and the app inside must have the same identifier, a newer version and an intact signature before it replaces the running copy; the old copy goes to the Trash. Turn automatic checks off to stop the app contacting api.github.com.

## Develop

`scripts/test.sh` runs every test and the app self-test. To publish a build the app can update to, set the version in `VERSION`, commit and push, then run `scripts/release.sh notes.md`: it tests, builds, zips, and uploads the zip with its `.sha256` file. The in-app updater (General → Updates) only installs releases that have that checksum. See [ARCHITECTURE.md](ARCHITECTURE.md) for the structure and the rules for new features.

Inspired by Droppy, Vorssaint, Raycast and Alfred. All code here is original; the project is not affiliated with any of them.

## Features

### Input & Gestures

| Feature | What it does | Status |
|---|---|---|
| **Scroll Reverser** | Set the scroll direction for mouse and trackpad separately. | Stable |
| **Smooth Scrolling** | Gives notched mouse wheels a smooth, gliding scroll. | Stable |
| **Trackpad Gestures** | Run commands with 3, 4 or 5 finger taps, swipes and pinches. | Experimental |
| **Mouse Gestures** | Hold the right button and draw a direction to run an action. | Stable |
| **Mouse Buttons** | Use the extra mouse buttons for back, forward or any command. | Stable |
| **Middle Click** | Tap or click with three fingers for a middle click. | Experimental |
| **Hot Corners** | Run an action when the pointer rests in a screen corner. | Stable |
| **App Hotkeys** | Open apps, files and links with your own shortcuts. | Stable |
| **Hyper Key** | Caps Lock becomes ⌃⌥⇧⌘ when held and Escape when tapped. | Beta |
| **No Mouse Acceleration** | The pointer moves exactly as far as the mouse does. | Beta |
| **Cursor Highlight** | A ring, halo, bar or spotlight that follows the pointer and pulses on clicks. | Stable |
| **Magnifier** | A live zoom lens that follows the pointer. | Stable |
| **Show Keys** | Shows the keys you press on screen, for demos and recordings. | Stable |
| **Keyboard Sounds** | Every key sounds like a mechanical switch. | Stable |
| **Cleaning Mode** | Locks the keyboard and trackpad for a moment so you can wipe them. | Stable |
| **Quick Menu** | Your own menu anywhere, with a modifier key and a right click. | Stable |
| **Auto Clicker** | Clicks repeatedly where the pointer is. | Stable |
| **Stay Active** | Nudges the pointer by a pixel when you are away, so apps keep showing you as active. | Stable |

### Audio

| Feature | What it does | Status |
|---|---|---|
| **App Volume** | Volume, mute and output device for each app, up to 150%. | Beta |
| **Audio Switcher** | Switch speakers and microphones quickly, with favourites that take over when connected. | Stable |
| **Mute Microphone** | One switch that mutes every microphone, with an indicator on screen. | Stable |
| **Dynamic Sound** | Evens out loud and quiet passages, with optional bass and voice boost. | Beta |

### Capture

| Feature | What it does | Status |
|---|---|---|
| **Instant Screenshots** | ⇧⌘3 and ⇧⌘4 save straight to your folder, without the floating thumbnail. | Stable |
| **Screenshots** | Capture an area, window or screen, then copy, save, mark up, pin or drag it. | Stable |
| **Screen Recorder** | Record a screen, window or area to MP4, with sound and GIF export. | Beta |
| **Grab Text** | Select part of the screen to copy its text, QR code or barcode. | Stable |
| **Colour Picker** | Pick any colour on screen and copy its code. | Stable |
| **Pixel Ruler** | Drag anywhere on screen to measure a distance. | Stable |

### Windows

| Feature | What it does | Status |
|---|---|---|
| **Window Snapping** | Move windows to halves, thirds and quarters with shortcuts or by dragging to a screen edge. | Stable |
| **Grab Windows Anywhere** | Hold a modifier and drag anywhere in a window to move it, or drag with the right button or Shift to resize it. | Stable |
| **Window Switcher** | Switch between single windows instead of apps, with live pictures, search and quick actions. | Stable |
| **Dock Previews** | Rest the pointer on a Dock icon to see that app's windows. Click one to open it, or close and minimize it from there. | Stable |
| **Red Button Quits** | Closing an app's last window with the red button quits the app. | Stable |
| **Focus Guard** | Stops other apps from pulling you out of a full-screen app. You are told who tried. | Beta |
| **Window Layouts** | Saves where your windows are under a name, opens the apps again and puts everything back, also when displays change. | Stable |
| **Pin Window on Top** | Keeps a live, resizable copy of any window floating above everything, with adjustable opacity. | Stable |
| **Tile All Windows** | Arranges all windows of a display or app in a grid, columns, rows or a cascade. | Stable |
| **Tidy Windows** | Commands to minimize everything else, hide other apps or show the desktop. | Stable |
| **Focus Follows Mouse** | Focuses and raises the window under the pointer after a short pause. | Stable |
| **Hide Idle Apps** | Hides or quits apps you have not used for a while. | Stable |
| **Borderless Window** | Makes the focused window fill the display with its title bar tucked away, on a black backdrop. | Experimental |

### Displays & Power

| Feature | What it does | Status |
|---|---|---|
| **Display Control** | Real brightness, contrast, volume and input controls for external monitors, dimming below the minimum, and brightness keys for the display under the pointer. | Experimental |
| **Display Modes** | Every resolution and refresh rate your displays offer, including the sharp HiDPI ones System Settings hides. Also rotation, mirroring and the main display. | Beta |
| **Stay Awake** | Keeps the Mac awake for a set time, until an app quits or while downloading, even with the lid closed. | Stable |
| **Video After Wake Fix** | Pauses video before sleep and starts it again only once the sound hardware is really running. | Experimental |
| **Run Shortcuts on Sleep and Wake** | Runs one of your Shortcuts when the Mac sleeps, wakes, its lid moves or power changes. | Stable |
| **Night Tint** | Warmer, red or grey picture on a schedule, with exceptions for apps where colour matters. | Stable |
| **Brightness per App** | Sets your displays to a brightness you choose while an app is in front, then goes back. | Experimental |
| **XDR Brightness** | Uses the HDR headroom of XDR displays to make everything brighter than the normal maximum. | Experimental |
| **Turn Off a Display** | Disconnects one display in software without unplugging it, or just covers it in black. | Experimental |
| **Text Clarity** | Sets how strongly macOS thickens text, and explains what would make each display sharper. | Stable |

### Notch

| Feature | What it does | Status |
|---|---|---|
| **Notch** | Turns the notch, or the top centre of any display, into a place for widgets, files and live activities. | Stable |
| **Now Playing** | Shows and controls what is playing in any app, with artwork, scrubber and volume. | Experimental |
| **Lyrics** | Shows the line being sung under the notch. Sends title, artist, album and length to lrclib.net. | Stable |
| **Volume & Brightness in the Notch** | Shows volume, brightness and microphone changes in the notch instead of the macOS overlay. | Beta |
| **File Shelf** | Drop files on the notch to hold them, then drag them out, share, AirDrop or compress them. | Stable |
| **Calendar** | Your next events in the notch, with a button to join video calls. | Stable |
| **Reminders** | See, add and complete reminders from the notch. | Stable |
| **Meeting Controls** | Notices a call in progress and lets you mute the microphone, leave, or join the next meeting. | Beta |
| **Notifications in the Notch** | Repeats notifications from other apps in the notch as they arrive. Nothing is stored on disk or sent anywhere. | Beta |
| **Pomodoro** | Focus and break timer with a countdown in the notch. | Stable |
| **Timers & Stopwatch** | Several timers at once and a stopwatch with laps. | Stable |
| **Breathing** | Guided breathing with a calm animation and optional interval bells. | Stable |
| **Break Reminders** | Reminds you to rest your eyes (20-20-20), stand up and drink water. Counts only time you are active. | Stable |
| **Weather** | Forecast for a city you choose. Contacts open-meteo.com; your location is not read. | Stable |
| **Stocks & Crypto** | Prices with a small chart of the day. Contacts Yahoo Finance for stocks and CoinGecko for crypto. | Beta |
| **Camera Mirror** | Check how you look before a call. The camera runs only while the mirror is visible; nothing is recorded. | Stable |
| **Teleprompter** | Scrolls your script right below the camera. | Stable |
| **Notch Pet** | A small pixel pet that reacts to typing, music, a busy processor and breaks. Feed it and stroke it. | Stable |
| **Quick Note** | Three scratchpads in the notch, saved as plain text files on this Mac. | Stable |
| **Terminal** | A small zsh terminal in the notch. A command runs only when you press Return. | Stable |
| **Countdowns** | Days until birthdays, trips and deadlines. | Stable |
| **World Clock** | The time in other cities. | Stable |
| **Year Progress** | How much of the year, month and day has passed. | Stable |
| **Quick Launch** | Your favourite apps, files and links as tiles in the notch. | Stable |
| **Quick Toggles** | Dark mode, desktop icons, hidden files and more as buttons in the notch. | Stable |
| **Edge Glow** | A soft coloured edge around the notch that reacts to music, charging and notifications. | Stable |
| **Charging Animation** | Shows the battery in the notch when you plug in, unplug or run low. | Stable |

### Launcher

| Feature | What it does | Status |
|---|---|---|
| **Launcher** | Open apps, files, settings and every BigQoL command from the keyboard. Also calculates, converts and defines words. Contacts frankfurter.dev only when you type a currency conversion. | Stable |
| **Script Commands** | Adds your own scripts from a folder to the launcher. Reads @title and @mode headers, including those of Raycast script commands. | Stable |

### Productivity

| Feature | What it does | Status |
|---|---|---|
| **Clipboard History** | Keeps what you copy so that you can search and paste it later. Everything stays on this Mac in a folder only your account can read. | Stable |
| **Snippets** | Type a short trigger and it turns into the full text, with dates, clipboard contents and cursor position. | Stable |
| **Paste as Plain Text** | Pastes the clipboard without fonts, colours or links. Give it a shortcut of your choice. | Stable |
| **Text Tools** | Change case, format JSON, encode, decode, hash, sort and count text. Works offline. | Stable |
| **Emoji Picker** | Find emoji by name and insert them into any app. | Stable |
| **Quick Translate** | Translates selected or typed text with Apple's on-device translation. | Stable |
| **Dictionary Lookup** | Shows the definition of the selected word from the dictionaries on this Mac. | Stable |
| **Quick Notes** | A small notes window backed by Markdown files. Can exchange notes with a “BigQoL” folder in Apple Notes when you press Sync. | Stable |
| **Bookmarks & Reading List** | Save links from any app, tag them and keep a list to read later. Loads the page title from the website you save. | Stable |
| **Focus Session** | A focus timer that hides the apps and websites you choose while it runs. | Stable |
| **Habits** | Tick off daily habits and keep your streak. | Stable |
| **Time Tracker** | Shows how long you use each app. The record never leaves this Mac and holds only app names and times. | Stable |
| **Background Remover** | Cuts out the subject of a picture and saves a transparent PNG, on this Mac. Also converts, shrinks and strips location data from pictures. | Stable |

### AI

| Feature | What it does | Status |
|---|---|---|
| **AI Chat** | Chat with Claude, any OpenRouter model, a local model (Ollama, LM Studio) or Apple's on-device model. Sends your messages only to the provider you choose. | Stable |
| **AI Text Actions** | Rewrites, corrects, summarises or explains the text you have selected. Uses the provider chosen in AI Chat. | Stable |
| **AI Agent** | Gives an AI model a task it can carry out with BigQoL commands, file search and, if you approve each one, scripts. Uses the provider chosen in AI Chat. | Beta |
| **Coding Agents** | Shows Claude Code and Codex sessions running in terminals on this Mac and tells you when one goes quiet. | Beta |
| **Dictation** | Speak and have the text typed into any app. Also transcribes audio and video files. Speech is recognised on this Mac. | Stable |
| **MCP** | Lets AI apps such as Claude run your BigQoL commands, and gives the AI Agent tools from other MCP servers. | Beta |
| **AI Usage** | Counts the tokens Claude Code and Codex used on this Mac and shows your OpenRouter credit. Contacts openrouter.ai only if you added its key in AI Chat. | Stable |

### Integrations

| Feature | What it does | Status |
|---|---|---|
| **Quick AirDrop** | Send the Finder selection, dropped files or the clipboard with AirDrop. | Stable |
| **LocalSend** | Sends files to and receives files from LocalSend apps on phones and computers in the same network. Every incoming transfer asks first. | Beta |
| **Obsidian** | Adds quick thoughts to today's daily note and searches your vault. Works directly on the vault's files. | Stable |
| **Things** | Adds tasks to Things and shows your Today list. | Stable |
| **Reminders** | Adds reminders in plain words, such as “Pay rent 1 feb at 9am”, and shows what is due today. | Stable |
| **Plane** | Lists, adds and completes work items of a Plane project. Contacts the Plane server you enter. | Stable |
| **Linear** | Your assigned issues and unread notifications; adds and completes issues. Contacts api.linear.app. | Stable |
| **GitHub** | Your pull requests with their checks, review requests, notifications and workflow runs. Contacts api.github.com. | Stable |
| **Xcode Builds** | Shows the result, duration and error count of your latest Xcode builds from the logs on this Mac. | Stable |
| **Sales** | Revenue of today, 7 and 30 days from Stripe, Gumroad and Lemon Squeezy. Contacts only the services you add a key for. | Stable |

### Cleanup

| Feature | What it does | Status |
|---|---|---|
| **System Cleaner** | Finds caches, logs and leftovers that can be removed safely, shows every one, and moves what you tick to the Trash. | Stable |
| **App Uninstaller** | Removes an app together with the files it left around the system. You review every file first. | Stable |
| **Installer Cleanup** | After you copy an app to Applications, ejects the disk image it came from and moves the .dmg to the Trash. | Stable |
| **Large and Old Files** | Lists your biggest files, and those you have not opened for a long time. | Stable |
| **Duplicate Finder** | Finds files with identical contents. At least one copy is always kept. | Stable |
| **Disk Map** | Shows what fills a folder as a map. Click a folder to go into it. | Stable |
| **Tidy Downloads** | Sorts loose files in Downloads or on the Desktop into folders by type and age. Preview first, undo afterwards. | Stable |
| **Trash Reminder** | Reminds you when the Trash grows large, and can let Finder empty old items by itself. | Stable |
| **Empty Folders and .DS_Store** | Cleans a disk or folder of Finder's hidden .DS_Store files, Windows thumbnails and empty folders. | Stable |
| **Clear Recent Items** | Clears the lists of recently used files, apps and servers. The files themselves stay. | Stable |
| **Apple Intelligence and Siri** | Shows how much space Apple's AI and Siri files take, and helps you turn the features off. | Beta |
| **Memory and Swap** | Shows memory pressure and swap, which apps cause it, and helps you free it. | Stable |

### System

| Feature | What it does | Status |
|---|---|---|
| **Menu Bar Organizer** | Hides menu bar icons behind an arrow and changes the space between them. | Experimental |
| **Dock Tweaks** | Hidden Dock options: hide speed, spacers, recent apps, scroll to open, locked size and single-app mode. | Stable |
| **Dock Widgets** | A small bar beside the Dock with the time, battery and processor load. | Stable |
| **Quick Bar** | A second small dock with apps, folders and files you pick, at the pointer or a screen edge. | Stable |
| **Fold Animation** | The picture folds along the middle like a laptop when displays turn off and unfolds when they wake. Also shows the lid angle. | Stable |
| **Startup Manager** | Shows what starts by itself, turns it on or off, and opens your own apps in order after login. | Stable |
| **Gatekeeper** | Shows the state of macOS's check for downloaded apps, unblocks a single app, and guides you through turning the check off for a while. | Stable |
| **Smoother macOS** | Finds out what slows your Mac down, and shortens animations so that it feels faster. | Beta |
| **Finder Tweaks** | Switches for Finder that its settings do not show. | Beta |
| **Hidden Settings** | Small useful system switches: crash dialogs, save panels, typing and screenshots. | Beta |
| **System Monitor** | Processor, graphics, memory, disk, network, temperatures and power, in the notch and the menu bar. | Beta |
| **Fans** | Shows fan speeds and temperatures. | Experimental |
| **Batteries** | Charge of your Mac and Bluetooth devices, battery health, and a warning before one runs out. | Stable |
| **Processes** | Lists what is running by processor and memory use, and lets you quit it. | Stable |
| **Ports** | Shows which programs wait for network connections, and lets you stop them. | Stable |
| **Network Tools** | Addresses, Wi-Fi quality, speed test, ping and DNS. Your public address is fetched from ipify.org only when you click; the speed test uses Apple's servers. | Stable |
| **Homebrew Updates** | Lists outdated Homebrew packages and apps and updates those you choose. Homebrew contacts its own servers. | Stable |
| **App Updates** | Checks installed apps for new versions. Asks each app's own update address and the public Homebrew list (formulae.brew.sh), only when you click. | Beta |
| **Privacy Check** | Lists which apps may use your camera, microphone, screen, files and so on. | Experimental |
| **USB Watch** | Tells you when a USB device connects or disconnects, and ejects all external disks at once. | Stable |
| **Restart Reminder** | Reminds you to restart after many days. A restart clears swap and stuck processes. | Stable |
| **Spotlight Index** | Shows whether Spotlight is indexing, rebuilds a broken index, and turns indexing off for a disk. | Stable |
| **Finder Actions** | Actions for the files selected in Finder: copy path, checksum, convert and resize images, zip, lock, rename many, new file, open in Terminal. | Stable |

Total: 145
