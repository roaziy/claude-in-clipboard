// ClaudeClip: menu bar app. Tap Fn, type a prompt blind, press Enter.
// Claude Code reads your current VS Code project and puts code on the clipboard.
// Double-tap Fn clears the clipboard.
import Cocoa
import ApplicationServices
import Security

let systemPrompt = """
You run headless behind a clipboard hotkey. The user is coding in this project. \
Read the codebase as needed (Read/Grep/Glob) so the code matches its existing style, imports and conventions. \
Your final reply is copied straight to the clipboard and pasted into the editor, so reply with ONLY the code: \
no explanation, no markdown fences, no preamble. If the answer spans several files, put a comment line with \
the file path before each file's code. If the request is unclear, make the most reasonable assumption and still reply with code only.
"""

// Fn released sooner = tap; held longer = clipboard ghost. Raise it if slow taps open the ghost instead of the prompt.
let holdTime = 0.2
// Fn held this long (no other key) opens the delete-everything confirmations.
let wipeHoldTime = 10.0

// Official native installer: https://docs.claude.com/en/docs/claude-code/setup
let installScript = "set -o pipefail; curl -fsSL https://claude.ai/install.sh | bash"

// Logs out, deletes every session, setting and memory, then uninstalls whichever way Claude Code was installed.
// Exits 1 if a `claude` is still on the PATH afterwards.
let wipeScript = """
claude auth logout; claude purge --all --yes
command -v brew >/dev/null && brew uninstall --cask claude-code
command -v npm >/dev/null && npm uninstall -g @anthropic-ai/claude-code
rm -rf ~/.claude ~/.claude.json*(N) ~/.local/bin/claude ~/.local/share/claude ~/.local/state/claude \
  ~/.cache/claude ~/Library/Caches/claude-cli-nodejs
rehash
if p=$(command -v claude); then echo "Still installed at $p"; exit 1; fi
exit 0
"""

// MARK: - Pure logic (checked by --selftest)

/// Text for the hold-Fn overlay (it scrolls); capped so a huge clipboard stays fast to lay out.
func ghostPreview(_ s: String?, maxLines: Int = 2000, maxCols: Int = 300) -> String {
    guard let s, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "No text on clipboard" }
    let lines = s.components(separatedBy: "\n")
    let shown = lines.prefix(maxLines).map { String($0.prefix(maxCols)) }.joined(separator: "\n")
    return lines.count > maxLines ? shown + "\n… \(lines.count - maxLines) more lines" : shown
}

func stripFences(_ s: String) -> String {
    var lines = s.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
    if lines.first?.hasPrefix("```") == true { lines.removeFirst() }
    if lines.last?.hasPrefix("```") == true { lines.removeLast() }
    return lines.joined(separator: "\n")
}

/// VS Code titles look like "● App.tsx — my-app". Match a title part to a folder name, else newest folder.
func pickProject(windowTitle: String?, recent: [URL]) -> URL? {
    let parts = Set((windowTitle ?? "")
        .components(separatedBy: " — ").flatMap { $0.components(separatedBy: " - ") }
        .map { $0.trimmingCharacters(in: .whitespaces) })
    return recent.first { parts.contains($0.lastPathComponent) } ?? recent.first
}

/// Menu line from `claude auth status --json`.
func accountLabel(_ d: [String: Any]?) -> String {
    guard let d else { return "Claude: unknown (is Claude Code installed?)" }
    guard d["loggedIn"] as? Bool == true else { return "Claude: not logged in" }
    let plan = (d["subscriptionType"] as? String).map { " · " + $0.capitalized } ?? ""
    return "Claude: " + (d["email"] as? String ?? "logged in") + plan
}

/// Printable ASCII only: a sign-in code goes to a terminal, where control characters act as keystrokes.
func cleanCode(_ s: String) -> String {
    String(String.UnicodeScalarView(s.unicodeScalars.filter { $0.value > 0x20 && $0.value < 0x7F }))
}

/// Long-lived token from `claude setup-token`. Spaces and line breaks from a wrapped terminal copy are dropped.
func cleanToken(_ s: String) -> String? {
    let t = cleanCode(s)
    return t.hasPrefix("sk-ant-") ? t : nil
}

/// Last readable line of CLI output (colors stripped), for error messages.
func lastLine(_ s: String) -> String {
    s.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[ -/]*[@-~]", with: "", options: .regularExpression)
        .components(separatedBy: .newlines)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .last { !$0.isEmpty } ?? ""
}

// MARK: - Shell

/// Login shell finds `claude` on your PATH, or in ~/.local/bin where the official installer puts it.
/// Args go in as "$@", never parsed by the shell. A pasted token is passed as CLAUDE_CODE_OAUTH_TOKEN.
func shell(_ script: String, _ args: [String] = [], token: String? = nil) -> Process {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/zsh")
    p.arguments = ["-lc", "PATH=\"$PATH:$HOME/.local/bin\"; " + script, "zsh"] + args
    if let token {
        p.environment = ProcessInfo.processInfo.environment.merging(["CLAUDE_CODE_OAUTH_TOKEN": token]) { $1 }
    }
    return p
}

/// Runs in the background; `done` gets the exit code and stdout+stderr on the main thread.
func launch(_ p: Process, _ done: @escaping (Int32, String) -> Void) {
    let out = Pipe()
    p.standardOutput = out
    p.standardError = out
    do { try p.run() } catch { return done(-1, error.localizedDescription) }
    DispatchQueue.global().async {
        let o = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        DispatchQueue.main.async { done(p.terminationStatus, o) }
    }
}

/// The pasted long-lived token, kept in the login Keychain.
enum TokenStore {
    static let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                       kSecAttrService as String: "ClaudeClip",
                                       kSecAttrAccount as String: "claude-oauth-token"]
    static func get() -> String? {
        var r: CFTypeRef?
        let q = query.merging([kSecReturnData as String: true]) { $1 }
        guard SecItemCopyMatching(q as CFDictionary, &r) == errSecSuccess, let d = r as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    @discardableResult static func set(_ v: String?) -> Bool {
        SecItemDelete(query as CFDictionary)
        guard let v else { return true }
        return SecItemAdd(query.merging([kSecValueData as String: Data(v.utf8)]) { $1 } as CFDictionary, nil) == errSecSuccess
    }
}

struct TapDetector {
    var downAt: Double?
    /// True when Fn was pressed and released quickly with no other key in between.
    mutating func fn(down: Bool, at t: Double) -> Bool {
        if down { downAt = t; return false }
        defer { downAt = nil }
        guard let d = downAt else { return false }
        return t - d < holdTime
    }
    mutating func otherKey() { downAt = nil }
}

// MARK: - VS Code lookup

/// Folders VS Code has opened, newest first (from its per-workspace storage).
func recentVSCodeFolders() -> [URL] {
    let fm = FileManager.default
    let root = fm.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Code/User/workspaceStorage")
    guard let dirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return [] }
    return dirs.compactMap { d -> (Date, URL)? in
        guard let data = try? Data(contentsOf: d.appendingPathComponent("workspace.json")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let s = obj["folder"] as? String, let u = URL(string: s), u.isFileURL,
              fm.fileExists(atPath: u.path) else { return nil }
        let m = (try? d.appendingPathComponent("state.vscdb")
            .resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        return (m, u)
    }.sorted { $0.0 > $1.0 }.map { $0.1 }
}

func vscodeWindowTitle() -> String? {
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.microsoft.VSCode").first
    else { return nil }
    let ax = AXUIElementCreateApplication(app.processIdentifier)
    var win: CFTypeRef?, title: CFTypeRef?
    guard AXUIElementCopyAttributeValue(ax, kAXFocusedWindowAttribute as CFString, &win) == .success,
          let w = win else { return nil }
    AXUIElementCopyAttributeValue(w as! AXUIElement, kAXTitleAttribute as CFString, &title)
    return title as? String
}

// MARK: - App

final class KeyPanel: NSPanel { override var canBecomeKey: Bool { true } }

final class GhostView: NSView {
    override func draw(_ r: NSRect) {
        NSColor.black.withAlphaComponent(0.7).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).fill()
    }
}

final class App: NSObject, NSApplicationDelegate, NSTextFieldDelegate, NSWindowDelegate, NSMenuDelegate {
    let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let info = NSMenuItem(title: "Ready", action: nil, keyEquivalent: "")
    let projectItem = NSMenuItem(title: "VS Code: …", action: nil, keyEquivalent: "")
    let accountItem = NSMenuItem(title: "Claude: …", action: nil, keyEquivalent: "")
    lazy var installItem = item("Install Claude Code", #selector(install))
    lazy var loginItems = [item("Log In with Browser…", #selector(loginBrowser)),
                           item("Log In with Token…", #selector(loginToken))]
    lazy var logoutItem = item("Log Out", #selector(logout))
    var modelItems: [NSMenuItem] = []
    // Aliases: Claude Code resolves them to the newest Opus / Sonnet, so this never goes stale.
    var model: String { UserDefaults.standard.string(forKey: "model") ?? "opus" }
    let panel = KeyPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 24),
                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    let field = NSTextField()
    let ghost = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    let ghostScroll = NSTextView.scrollableTextView()
    let ghostFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    var ghostTimer: DispatchWorkItem?
    var wipeTimer: DispatchWorkItem?
    var ghostWatch: Timer?
    var tap = TapDetector()
    var lastTap = 0.0
    var task: Process?
    var loginTask: Process?
    var revert: DispatchWorkItem?

    func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
        i.target = self
        return i
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        let menu = NSMenu()
        for item in [info, projectItem, accountItem] { item.isEnabled = false }
        menu.addItem(info)
        menu.addItem(.separator())
        menu.addItem(projectItem)
        menu.addItem(accountItem)
        menu.addItem(.separator())
        let header = NSMenuItem(title: "Model", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        for (alias, name) in [("opus", "Opus (latest)"), ("sonnet", "Sonnet (latest)")] {
            let item = NSMenuItem(title: name, action: #selector(pickModel(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = alias
            menu.addItem(item)
            modelItems.append(item)
        }
        menu.addItem(.separator())
        installItem.isHidden = true
        for i in [installItem] + loginItems + [logoutItem, item("Delete Claude Code and All Data…", #selector(confirmWipe))] {
            menu.addItem(i)
        }
        menu.addItem(.separator())
        menu.delegate = self
        menu.addItem(NSMenuItem(title: "Quit ClaudeClip", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        status.menu = menu
        setIcon(idleIcon)

        // Hidden Edit menu: without it ⌘V/⌘C/⌘A do nothing in the login and token fields (menu bar apps have no menu).
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let editItem = NSMenuItem()
        editItem.submenu = edit
        NSApp.mainMenu = NSMenu()
        NSApp.mainMenu!.addItem(editItem)
        refreshAccount(onLaunch: true) // first run: offers to install Claude Code, then to log in

        // ponytail: invisible by design (alpha 0). Set to 1 to debug the prompt box.
        panel.alphaValue = 0
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.delegate = self
        field.frame = panel.contentView!.bounds
        field.delegate = self
        panel.contentView!.addSubview(field)

        // Hold-Fn clipboard ghost: translucent, scrollable, never takes focus.
        ghost.isOpaque = false
        ghost.backgroundColor = .clear
        ghost.hasShadow = false
        ghost.animationBehavior = .none // appear/disappear instantly, no system fade
        ghost.alphaValue = 0.9 // overlay opacity: lower = fainter
        ghost.ignoresMouseEvents = false // receives scroll-wheel/trackpad events while Fn is held
        ghost.level = .statusBar
        ghost.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        ghost.contentView = GhostView()
        ghostScroll.drawsBackground = false
        ghostScroll.hasHorizontalScroller = true
        ghostScroll.autohidesScrollers = true
        ghostScroll.scrollerStyle = .overlay
        let tv = ghostScroll.documentView as! NSTextView
        tv.isEditable = false
        tv.isSelectable = false
        tv.drawsBackground = false
        tv.textContainerInset = .zero
        tv.textContainer!.lineFragmentPadding = 0
        tv.textContainer!.widthTracksTextView = false // long lines scroll sideways instead of wrapping
        tv.textContainer!.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.isHorizontallyResizable = true
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        ghost.contentView!.addSubview(ghostScroll)

        // Watching the Fn key system-wide needs Accessibility permission.
        if !AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary) {
            info.title = "Grant Accessibility in System Settings, then relaunch"
        }
        NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] in self?.flags($0) }
        NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] in self?.flags($0); return $0 }
        NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] _ in self?.otherKey() }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] in self?.otherKey(); return $0 }
    }

    func flags(_ e: NSEvent) {
        guard e.keyCode == 63 else { otherKey(); return } // 63 = Fn / Globe
        let down = e.modifierFlags.contains(.function)
        if down { scheduleGhost() } else { hideGhost() }
        if tap.fn(down: down, at: e.timestamp) { onTap(at: e.timestamp) }
    }

    func otherKey() { // Fn+arrow etc. is a shortcut, not a tap or a hold
        tap.otherKey()
        hideGhost()
    }

    // MARK: Ghost

    func scheduleGhost() {
        ghostTimer?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.showGhost() }
        ghostTimer = w
        DispatchQueue.main.asyncAfter(deadline: .now() + holdTime, execute: w)
        // Still holding Fn after 10 s, no other key: shortcut to the same two delete confirmations as the menu.
        wipeTimer?.cancel()
        let x = DispatchWorkItem { [weak self] in
            guard NSEvent.modifierFlags.contains(.function), NSApp.modalWindow == nil else { return }
            self?.hideGhost()
            self?.confirmWipe()
        }
        wipeTimer = x
        DispatchQueue.main.asyncAfter(deadline: .now() + wipeHoldTime, execute: x)
    }

    func showGhost() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let area = screen?.visibleFrame, let tv = ghostScroll.documentView as? NSTextView,
              let lm = tv.layoutManager, let tc = tv.textContainer else { return }
        let pb = NSPasteboard.general // password managers tag copied secrets as concealed
        let secret = pb.types?.contains(.init("org.nspasteboard.ConcealedType")) == true
        let text = secret ? "Hidden: password" : ghostPreview(pb.string(forType: .string))
        tv.textStorage?.setAttributedString(NSAttributedString(string: text,
            attributes: [.font: ghostFont, .foregroundColor: NSColor.white]))
        lm.ensureLayout(for: tc)
        let used = lm.usedRect(for: tc).size, pad: CGFloat = 16
        let w = min(ceil(used.width), area.width * 0.9 - pad * 2), h = min(ceil(used.height), area.height * 0.9 - pad * 2)
        let W = w + pad * 2, H = h + pad * 2
        // Centered on the pointer (kept on screen) so scrolling lands on the preview, not the app behind it.
        let x = min(max(mouse.x - W / 2, area.minX), area.maxX - W)
        let y = min(max(mouse.y - H / 2, area.minY), area.maxY - H)
        ghost.setFrame(NSRect(x: x, y: y, width: W, height: H), display: false)
        ghostScroll.frame = NSRect(x: pad, y: pad, width: w, height: h)
        tv.sizeToFit()
        tv.scroll(.zero) // start at the top
        ghost.orderFrontRegardless()
        // Fn-up can be missed (secure input in password fields blocks key monitors), so poll the real key state.
        ghostWatch?.invalidate()
        ghostWatch = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            if !NSEvent.modifierFlags.contains(.function) { self?.hideGhost() }
        }
    }

    func hideGhost() {
        ghostTimer?.cancel()
        ghostTimer = nil
        wipeTimer?.cancel()
        wipeTimer = nil
        ghostWatch?.invalidate()
        ghostWatch = nil
        ghost.orderOut(nil)
    }

    func onTap(at t: Double) {
        if t - lastTap < 0.35 { // double tap: first tap opened the prompt, so close it and clear
            lastTap = 0
            hidePrompt()
            NSPasteboard.general.clearContents()
            NSSound(named: "Tink")?.play()
            flash("trash", "Clipboard cleared")
            return
        }
        lastTap = t
        panel.isVisible ? hidePrompt() : showPrompt()
    }

    // MARK: Prompt

    func showPrompt() {
        field.stringValue = ""
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
        setIcon("keyboard")
    }

    func hidePrompt() {
        guard panel.isVisible else { return }
        panel.orderOut(nil)
        field.stringValue = ""
        setIcon(idleIcon)
    }

    func control(_ c: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.insertNewline(_:)) {
            let prompt = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            hidePrompt()
            if !prompt.isEmpty { run(prompt) }
            return true
        }
        if sel == #selector(NSResponder.cancelOperation(_:)) { hidePrompt(); return true }
        return false
    }

    func windowDidResignKey(_ n: Notification) { hidePrompt() } // clicked elsewhere: don't trap keystrokes

    // MARK: Claude

    func run(_ prompt: String) {
        guard let dir = pickProject(windowTitle: vscodeWindowTitle(), recent: recentVSCodeFolders()) else {
            return fail("No VS Code project found")
        }
        task?.terminate() // ponytail: a new prompt replaces a running one
        let inp = Pipe(), out = Pipe(), err = Pipe()
        // Read-only tools: Claude can look at the code but can't edit files or run commands.
        // User settings only: a cloned repo's .claude/settings.json hooks would otherwise run shell commands.
        let p = shell("exec claude \"$@\"", ["-p", "--strict-mcp-config", "--no-session-persistence",
                                             "--setting-sources", "user", "--model", model,
                                             "--tools", "Read,Grep,Glob", "--append-system-prompt", systemPrompt],
                      token: TokenStore.get())
        p.currentDirectoryURL = dir
        p.standardInput = inp; p.standardOutput = out; p.standardError = err
        do { try p.run() } catch { return fail(error.localizedDescription) }
        task = p
        inp.fileHandleForWriting.write(Data(prompt.utf8)) // prompt via stdin, never via a shell string
        try? inp.fileHandleForWriting.close()
        revert?.cancel()
        setIcon("hourglass")
        info.title = "Working in \(dir.lastPathComponent) with \(model.capitalized)…"
        DispatchQueue.global().async {
            // ponytail: stderr read after stdout; would stall only if claude wrote >64KB to stderr
            let o = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let e = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            DispatchQueue.main.async { self.done(p, o, e) }
        }
    }

    func done(_ p: Process, _ out: String, _ err: String) {
        guard task === p else { return } // replaced by a newer prompt
        task = nil
        let code = stripFences(out)
        guard p.terminationStatus == 0, !code.isEmpty else { return fail(err.isEmpty ? out : err) }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        NSSound(named: "Glass")?.play()
        flash("checkmark.circle", "Copied \(code.components(separatedBy: "\n").count) lines")
    }

    func fail(_ msg: String) {
        task = nil
        NSSound(named: "Basso")?.play()
        revert?.cancel()
        setIcon("exclamationmark.triangle")
        info.title = "Error: " + msg.trimmingCharacters(in: .whitespacesAndNewlines).prefix(150)
    }

    // MARK: Menu

    func menuWillOpen(_ m: NSMenu) {
        let dir = pickProject(windowTitle: vscodeWindowTitle(), recent: recentVSCodeFolders())
        projectItem.title = "VS Code: " + (dir?.lastPathComponent ?? "no project found")
        if #available(macOS 14.4, *) { projectItem.subtitle = dir.map { ($0.path as NSString).abbreviatingWithTildeInPath } }
        refreshAccount() // async: menu shows the last known account until this returns
        for item in modelItems { item.state = item.representedObject as? String == model ? .on : .off }
    }

    @objc func pickModel(_ item: NSMenuItem) {
        UserDefaults.standard.set(item.representedObject as? String, forKey: "model")
    }

    func refreshAccount(onLaunch: Bool = false) {
        let token = TokenStore.get()
        launch(shell("exec claude auth status --json 2>/dev/null", token: token)) { code, out in
            let d = (try? JSONSerialization.jsonObject(with: Data(out.utf8))) as? [String: Any]
            let missing = code == 127 // zsh: command not found
            let loggedIn = d?["loggedIn"] as? Bool == true || token != nil
            self.accountItem.title = missing ? "Claude Code: not installed" : accountLabel(d)
            self.installItem.isHidden = !missing
            for i in self.loginItems { i.isHidden = missing || loggedIn }
            self.logoutItem.isHidden = !loggedIn
            guard onLaunch else { return }
            if missing { self.offerInstall() } else if !loggedIn { self.offerLogin() }
        }
    }

    // MARK: Install & login

    func alert(_ title: String, _ text: String, _ buttons: [String], field: NSTextField? = nil) -> NSApplication.ModalResponse {
        NSApp.activate(ignoringOtherApps: true) // menu bar app: bring the alert to the front
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        for b in buttons { a.addButton(withTitle: b) }
        if let field {
            field.frame = NSRect(x: 0, y: 0, width: 320, height: 24)
            a.accessoryView = field
            a.window.initialFirstResponder = field
        }
        return a.runModal()
    }

    func offerInstall() {
        guard alert("Claude Code isn't installed",
                    "ClaudeClip runs on Claude Code. Install the official version now? It goes in ~/.local/bin, no Terminal needed.",
                    ["Install", "Later"]) == .alertFirstButtonReturn else { return }
        install()
    }

    @objc func install() {
        revert?.cancel()
        setIcon("hourglass")
        info.title = "Installing Claude Code…"
        launch(shell(installScript)) { code, out in
            guard code == 0 else { return self.fail("Install failed: " + lastLine(out)) }
            NSSound(named: "Glass")?.play()
            self.flash("checkmark.circle", "Claude Code installed")
            self.refreshAccount(onLaunch: true) // offers login next
        }
    }

    func offerLogin() {
        switch alert("Log in to Claude Code",
                     "Sign in with your browser, or paste a long-lived token made with `claude setup-token`.",
                     ["Browser", "Paste Token…", "Later"]) {
        case .alertFirstButtonReturn: loginBrowser()
        case .alertSecondButtonReturn: loginToken()
        default: break
        }
    }

    /// Runs `claude auth login` in a pseudo-terminal, as Terminal would, so it can take a pasted code
    /// when the browser can't hand the sign-in back. The dialog closes by itself once login finishes.
    @objc func loginBrowser() {
        let p = shell("exec claude auth login")
        p.arguments = ["-q", "/dev/null", "/bin/zsh"] + p.arguments!
        p.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        let inp = Pipe(), field = NSTextField()
        field.placeholderString = "Paste the code from the browser"
        p.standardInput = inp
        loginTask = p
        launch(p) { code, out in
            guard self.loginTask === p else { return } // cancelled
            self.loginTask = nil
            if NSApp.modalWindow != nil { NSApp.abortModal() }
            guard code == 0 else { return self.fail("Login failed: " + lastLine(out)) }
            TokenStore.set(nil) // the browser login replaces a pasted token
            NSSound(named: "Glass")?.play()
            self.flash("checkmark.circle", "Logged in")
            self.refreshAccount()
        }
        guard loginTask === p else { return } // failed to start
        var r = NSApplication.ModalResponse.alertFirstButtonReturn
        while r == .alertFirstButtonReturn {
            r = alert("Log in to Claude Code",
                      "Finish signing in in the browser that just opened. If the page shows a code, paste it here. " +
                      "This closes by itself once you're logged in.", ["Submit Code", "Cancel"], field: field)
            let code = cleanCode(field.stringValue)
            field.stringValue = ""
            if r == .alertFirstButtonReturn, !code.isEmpty {
                try? inp.fileHandleForWriting.write(contentsOf: Data((code + "\r").utf8)) // \r = Return in a terminal
            }
        }
        if r != .abort { loginTask = nil; p.terminate() } // Cancel
    }

    @objc func loginToken() {
        let field = NSSecureTextField()
        field.placeholderString = "sk-ant-…"
        guard alert("Log in with a token",
                    "On a Mac where Claude Code is logged in, run `claude setup-token` and paste the token it prints. " +
                    "ClaudeClip keeps it in your Keychain and uses it for every prompt.",
                    ["Save", "Cancel"], field: field) == .alertFirstButtonReturn else { return }
        guard let t = cleanToken(field.stringValue) else { return fail("That isn't a Claude token (they start with sk-ant-)") }
        guard TokenStore.set(t) else { return fail("Couldn't save the token to the Keychain") }
        NSSound(named: "Glass")?.play()
        flash("checkmark.circle", "Token saved")
        refreshAccount()
    }

    @objc func logout() {
        TokenStore.set(nil)
        launch(shell("exec claude auth logout")) { code, out in
            code == 0 ? self.flash("checkmark.circle", "Logged out") : self.fail("Logout failed: " + lastLine(out))
            self.refreshAccount()
        }
    }

    // MARK: Delete everything

    /// From the menu or by holding Fn 10 s. Two confirmations; Return and Esc both cancel.
    @objc func confirmWipe() {
        func ask(_ title: String, _ text: String, _ ok: String) -> Bool {
            NSApp.activate(ignoringOtherApps: true)
            let a = NSAlert()
            a.alertStyle = .critical
            a.messageText = title
            a.informativeText = text
            a.addButton(withTitle: "Cancel") // first button = Return, so Enter never deletes
            a.addButton(withTitle: ok).hasDestructiveAction = true
            return a.runModal() == .alertSecondButtonReturn
        }
        guard ask("Delete Claude Code and all its data?",
                  "This logs out, deletes every Claude Code chat session, setting, plugin and memory " +
                  "(~/.claude and ~/.claude.json), and uninstalls Claude Code. Quit any open Claude Code sessions first.",
                  "Continue"),
              ask("Are you sure?", "Everything Claude Code stored on this Mac will be gone. This can't be undone.",
                  "Delete Everything") else { return }
        task?.terminate()
        task = nil
        TokenStore.set(nil)
        revert?.cancel()
        setIcon("hourglass")
        info.title = "Deleting Claude Code…"
        launch(shell(wipeScript)) { code, out in
            self.refreshAccount()
            guard code == 0 else { return self.fail("Delete failed: " + lastLine(out)) }
            NSSound(named: "Glass")?.play()
            self.flash("trash", "Claude Code and all its data deleted")
        }
    }

    // MARK: Icon

    var idleIcon: String { task == nil ? "sparkles" : "hourglass" }

    func setIcon(_ name: String) {
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "ClaudeClip")
        img?.isTemplate = true
        status.button?.image = img
    }

    func flash(_ icon: String, _ text: String) {
        setIcon(icon)
        info.title = text
        revert?.cancel()
        let w = DispatchWorkItem { [weak self] in self.map { $0.setIcon($0.idleIcon) } }
        revert = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: w)
    }
}

// MARK: - Entry

if CommandLine.arguments.contains("--selftest") {
    precondition(stripFences("```tsx\nconst a = 1\n```") == "const a = 1")
    precondition(stripFences("const a = 1\n") == "const a = 1")
    let api = URL(fileURLWithPath: "/p/api"), app = URL(fileURLWithPath: "/p/my-app")
    precondition(pickProject(windowTitle: "● App.tsx — my-app", recent: [api, app]) == app)
    precondition(pickProject(windowTitle: "App.tsx — my-app-api", recent: [api, app]) == api) // no exact match → newest
    precondition(pickProject(windowTitle: nil, recent: []) == nil)
    precondition(ghostPreview(nil) == "No text on clipboard" && ghostPreview("  \n") == "No text on clipboard")
    precondition(ghostPreview("a\nb") == "a\nb")
    precondition(ghostPreview("1\n2\n3\n4", maxLines: 2) == "1\n2\n… 2 more lines")
    precondition(ghostPreview("abcdef", maxCols: 3) == "abc")
    precondition(accountLabel(["loggedIn": true, "email": "a@b.c", "subscriptionType": "max"]) == "Claude: a@b.c · Max")
    precondition(accountLabel(["loggedIn": false]).hasPrefix("Claude: not logged in"))
    precondition(accountLabel(nil).hasPrefix("Claude: unknown"))
    precondition(cleanCode(" ab#C-d_9\r\n\u{3}\t") == "ab#C-d_9")              // no Return / Ctrl-C keystrokes
    precondition(cleanToken("  sk-ant-oat01-abc\ndef \n") == "sk-ant-oat01-abcdef") // wrapped copy rejoined
    precondition(cleanToken("hello") == nil && cleanToken("") == nil)
    precondition(lastLine("\u{1B}[32mOpening browser\u{1B}[0m\r\nLogin failed: bad code\r\n\r\n") == "Login failed: bad code")
    precondition(lastLine("") == "")
    var t = TapDetector()
    precondition(!t.fn(down: true, at: 0) && t.fn(down: false, at: 0.1))   // quick tap
    precondition(!t.fn(down: true, at: 1) && !t.fn(down: false, at: 1.6))  // held too long
    _ = t.fn(down: true, at: 2); t.otherKey()
    precondition(!t.fn(down: false, at: 2.1))                               // Fn + another key
    print("selftest ok")
    exit(0)
}

// NSApplication must exist before App() creates its status item and windows:
// older macOS (14) aborts with "CGSConnectionByID ... is_initialized" otherwise.
signal(SIGPIPE, SIG_IGN) // writing to a claude that already exited must not kill the app
let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
