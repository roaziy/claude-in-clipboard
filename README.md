# ClaudeClip

Tap **Fn**, type a prompt (invisibly), press **Enter**. Claude Code reads the project open in VS Code and puts the code on your clipboard. Double-tap **Fn** to clear the clipboard.

It lives in the menu bar: no Dock icon, no window.

```
Fn  →  type "add a dark mode toggle to settings"  →  Enter  →  ⌘V
```

## Requirements

- macOS 13 or later, Apple Silicon (the Wi-Fi look-alike icon needs macOS 26 or later)
- [Claude Code](https://docs.claude.com/en/docs/claude-code). If it's missing, choose **Install Claude Code** in the menu, then **Log In**. No Terminal needed
- VS Code

## Install

**From a release:** download `ClaudeClip.zip` from [Releases](../../releases), unzip it and move `ClaudeClip.app` to `/Applications`. The app isn't notarized, so clear the download flag once:

```sh
xattr -dr com.apple.quarantine /Applications/ClaudeClip.app
```

**From source** (needs Xcode Command Line Tools: `xcode-select --install`):

```sh
git clone https://github.com/roaziy/claude-in-clipboard
cd claude-in-clipboard
./build.sh
open build/ClaudeClip.app
```

## Setup (once)

1. **Accessibility:** click **Turn On Accessibility…** in the menu (shown only while it's off; there's no pop-up at launch), turn on **ClaudeClip** in System Settings, then quit and reopen it. This lets it see the Fn key and read the VS Code window title. If the item keeps showing after you turned it on, the entry is from an older build: remove ClaudeClip from the list with **–** and turn it on again.
2. **Files:** the first time you prompt in a project inside Documents, Desktop or Downloads, macOS asks to let ClaudeClip access that folder. Click **Allow**. If you see `EPERM` in the menu, turn it on in System Settings → Privacy & Security → Files & Folders → ClaudeClip.
3. **Fn key:** System Settings → Keyboard → **Press 🌐 key to** → **Do Nothing**. Otherwise Fn also opens the emoji picker.
4. **No ✨ in the menu bar?** On macOS 26 or later, System Settings → Menu Bar → allow ClaudeClip. On a MacBook with a notch, icons that don't fit hide behind it: click the desktop (Finder's menus are short) and ⌘-drag ✨ to the right.
5. **Optional:** System Settings → General → Login Items → add ClaudeClip.

## Usage

| Do | Result |
| --- | --- |
| Tap Fn | Opens the invisible prompt |
| Type, then Enter | Sends it to Claude |
| Hold Fn, tap Shift (or tap both) | Opens an **edit** prompt: Claude changes the project's files itself, like Claude Code in a terminal, and the clipboard is left alone. It can also delete files (`rm`), `git clone` into the project and install packages (`npm`/`pnpm`/`yarn`/`bun` install or add with install scripts off, `pip install` of wheels only); every other command is blocked. The menu shows a one-line summary of what it changed. To take it back, hold Fn+Shift for 3 s or click **Undo Last Edit** in the menu: it puts the changed files back and deletes the files Claude created, no git needed. Only the last edit can be undone |
| Hold Fn, tap Option (or tap both) | Opens an **ask** prompt for a quick question from anywhere (browser, Notes, …), whether VS Code is open or not. Claude answers in plain text with no project and no tools; the answer goes to the clipboard and its first line shows in the menu. Hold Fn to read all of it |
| Hold Fn+Shift for 3 s | Undoes the last edit (same as **Undo Last Edit**). An orange 3…1 countdown shows at the right end of the menu bar; let go before it ends to cancel. With nothing to undo, the menu just says "Nothing to undo" (no sound) |
| Esc, tap Fn again, or click elsewhere | Cancels |
| Double-tap Fn | Clears the clipboard |
| Hold Fn (over 0.2 s) | Shows a preview of the clipboard under your pointer (nothing is pasted). Scroll it with the trackpad or mouse wheel. Release to hide it. Passwords copied from a password manager show as "Hidden" |
| Hold Fn, tap Control (or tap both) | Hides ✨; do it again to show it. It stays hidden after a restart until you tap again |
| Hold Fn+Control for 1 s | Adds a second menu bar icon that looks like macOS's Wi-Fi (shown as off); hold again to remove it. ✨ stays as it is. Clicking it opens a replica of the system Wi-Fi menu: the switch only changes the look, network rows join real saved or open networks. The first click asks for Location, because macOS only gives network names to apps that have it. macOS 26 or later. Remembered across restarts |
| Hold Fn, tap Command (or tap both) | Turns your Mac's real Wi-Fi off or on. A tiny dot flashes at the right end of the menu bar for half a second: green = on, red = off. Turning it on rejoins the network you were on, retrying for up to 30 s, even if another saved network is in range. That needs ClaudeClip's Location permission (asked the first time you open its Wi-Fi menu); without it, macOS picks the network as usual |
| Hold Fn+Option for 5 s | **Logs out and deletes Claude Code and ClaudeClip at once, with no confirmation.** Sessions in `~/.claude` are kept. A tiny red 5…1 countdown shows at the right end of the menu bar; let go before it ends to cancel (a quick tap opens the ask prompt instead) |

The menu bar icon shows what's happening:

| Icon | Meaning |
| --- | --- |
| ✨ | Ready |
| ⌨️ | Prompt open, typing |
| ✏️ | Edit prompt open (Fn+Shift); after an edit, ✏️ + sound means the files were changed |
| 💬 | Ask prompt open (Fn+Option); after the answer, 💬 + sound means it's on the clipboard |
| ⌛ | Claude is working (usually 5–20 s) |
| ✓ + sound | Code is on the clipboard |
| ⚠️ + sound | Failed. Click the icon to read the error |

Pick the model from the menu: **Opus (latest)** (default) or **Sonnet (latest)**. Both always use the newest version.

If an answer spans several files, they come as one block with a `// path/to/file` comment before each file.

## How it finds your project

1. Reads the title of VS Code's focused window, for example `index.tsx — my-app`. This works even when Chrome or another app is in front.
2. Matches `my-app` against the folders VS Code has opened (`~/Library/Application Support/Code/User/workspaceStorage`) to get the full path.
3. If nothing matches, uses the project you used most recently.

Click the menu bar icon to see which project it will use (name and path) and which Claude account and plan are logged in.

To pick the project yourself, hover **VS Code: …** in the menu. It lists the project of every open VS Code window; choose one and every prompt goes there (the menu shows **(picked)**) until you choose **Automatic (focused window)** again. Windows on other Spaces don't show up in the list; switch to their Space first.

## Claude Code account

All from the menu bar menu:

| Item | What it does |
| --- | --- |
| Install Claude Code | Shown when `claude` isn't found. Runs the official installer (`curl -fsSL https://claude.ai/install.sh \| bash`) into `~/.local/bin` |
| Log In with Browser… | Runs `claude auth login`. Sign in in the browser; if the page shows a code, paste it into the ClaudeClip box |
| Log In with Token… | Paste a long-lived token made with `claude setup-token` on another Mac. Kept in your Keychain and passed to Claude Code as `CLAUDE_CODE_OAUTH_TOKEN`. Handy on a borrowed Mac: no password typed there. Choose **12 Hours** to be logged out by itself after 12 hours (the menu shows "Logged in until 14:05", then "Logged out (time limit)"), or **Always** for no time limit |
| `--import-token` (no menu item) | For installer scripts: `printf %s "$token" \| /Applications/ClaudeClip.app/Contents/MacOS/ClaudeClip --import-token` saves the token like **Log In with Token…**, with no UI. Reads it from stdin only, never from arguments (those show in `ps`). Add `--expires-in <seconds>` (up to 30 days) for a time limit; without it there's none, and an earlier one is removed. Exit 0 saved, 1 not a token or a bad `--expires-in`, 2 Keychain save failed. A running ClaudeClip picks it up without a restart |
| Log Out | Forgets the pasted token (and its time limit) and runs `claude auth logout` |
| Cut Fingerprint Protocol… | Asks twice, then logs out, deletes `~/.claude.json` (your account info) and uninstalls Claude Code (native, Homebrew or npm). Then ClaudeClip quits and deletes itself (its app, settings and macOS permissions). `~/.claude` (sessions, history, settings, skills, plugins) is kept. Holding Fn+Option for 5 s does the same without asking. Can't be undone |

## Privacy and safety

- Runs `claude -p` locally with your own Claude Code login. No other servers (Install Claude Code downloads from claude.ai, the official source).
- Clipboard prompts (Fn) give Claude read-only tools (`Read`, `Grep`, `Glob`), no commands.
- Edit prompts (Fn+Shift) add `Edit` and `Write`, approved automatically and limited to the project folder, plus three kinds of commands, which ClaudeClip itself checks before each one runs (a hook, not Claude's judgement): `rm` of paths inside the project, `git clone` from https/ssh into the project (no flags that could run commands), and package installs of registry names only, with install scripts off (`--ignore-scripts`; `pip` with `--only-binary=:all:`, so no `setup.py` runs), never global and never from a path, URL, git repo or tarball. Shell syntax (`;`, `&&`, `|`, `>`, `$`, backticks, globs, `~`) is refused. Edits and deletes outside the project, and edits inside `.git`, `.vscode`, `.idea`, `.claude`, `.husky` or `.yarn`, or to package-manager config and lockfiles (`.npmrc`, `.yarnrc.yml`, `.pnpmfile.cjs`, `package-lock.json`, …) and `.envrc`, are refused: changes there can make code run. Installs are also refused while `package.json` lists a dependency from outside the registry (git, file, link or URL, including in `overrides`, `resolutions` and `pnpm.overrides`) or a `packageManager` that isn't a plain `name@version`; run those yourself. `pip` never installs a local file or folder. Commands run only when ClaudeClip's check explicitly allows them, so if hooks are turned off in your Claude Code settings, edit prompts get no commands at all.
- The project's `.claude/settings.json` (including hooks) is ignored (`--setting-sources user`), so a cloned repo can't run commands on your Mac.
- Chats aren't saved (`--no-session-persistence`), so nothing appears in `claude --resume`.
- MCP servers are skipped (`--strict-mcp-config`), which roughly halves startup time.
- Your prompt is passed on stdin, never through a shell string.
- A pasted token (**Log In with Token…** or `--import-token`) is kept only in your Keychain and never printed or logged.
- A token with a time limit is deleted when the time is up: by ClaudeClip (checked every minute and on wake), and as a backup by a small background job, `~/Library/LaunchAgents/com.roaziy.claudeclip.expire.plist`, which uses only macOS's own tools, so it works even if ClaudeClip is deleted or never opened again. It checks every 5 minutes, then removes itself. macOS may show a "Background Items Added" notice when it's set up. Only tokens with a time limit get one; browser logins have no time limit.
- Undo keeps copies of the files from the last edit prompt in `~/Library/Caches/local.claudeclip/undo`. The next edit or Cut Fingerprint Protocol deletes them.
- The Wi-Fi look-alike scans nearby networks on your Mac; nothing is sent anywhere. Location access is only for network names, which macOS hides from apps without it.

## Limitations

- VS Code only, not Cursor or VS Code Insiders.
- Two open projects with the same folder name: it picks the newer one.
- Every prompt is a fresh chat, so no follow-ups.
- Building from source signs ad hoc, so macOS forgets the permissions after every rebuild. To keep them, put your own certificate's SHA-1 (from `security find-identity -v -p codesigning`) in a `.sign-identity` file next to `build.sh`. It's gitignored.
- Undo brings back deleted files and removes cloned folders, but can't reverse a package install: it restores `package.json` and the lockfile, and deletes `node_modules` only if the install created it. `pip install` goes into your Python environment and stays.
- Undo Last Edit restores whole files: changes you made yourself to those files after the edit are undone too. Folders Claude created stay, empty. It needs the edit prompt's backup hook, so `disableAllHooks` in your user settings turns undo off.
- You can't see what you type. To show the prompt box, set `panel.alphaValue = 1` in `main.swift` and rebuild.
- Wi-Fi look-alike: its switch only changes the look (Fn+Command switches the real Wi-Fi). The Personal Hotspot's bars, "4G" and battery are fixed values: macOS gives apps no iPhone data. New secured networks open Wi-Fi Settings instead of asking for a password. No Control Center tile (that needs an Xcode-signed extension).

## Development

| File | What |
| --- | --- |
| `main.swift` | The app |
| `wifi.swift` | The Wi-Fi look-alike icon and menu (from claude-in-hide) |
| `build.sh` | Builds `build/ClaudeClip.app`, runs the self-test, signs it ad hoc |
| `.github/workflows/release.yml` | Builds and publishes a release on every push to `main` |

Version numbers follow the commit type: `fix:` bumps the patch (`0.0.1 → 0.0.2`), `feat:` bumps the minor (`0.1.0 → 0.2.0`).

## License

[MIT](LICENSE): free to use, change and share, including commercially. Keep the copyright notice.

---

Not affiliated with Anthropic.
