// ClaudeClip: menu bar app. Tap Fn, type a prompt blind, press Enter.
// Claude Code reads your current VS Code project and puts code on the clipboard.
// Double-tap Fn clears the clipboard.
import Cocoa
import ApplicationServices
import Security
import CryptoKit
import CoreWLAN

let systemPrompt = """
You run headless behind a clipboard hotkey. The user is coding in this project. \
Read the codebase as needed (Read/Grep/Glob) so the code matches its existing style, imports and conventions. \
Your final reply is copied straight to the clipboard and pasted into the editor, so reply with ONLY the code: \
no explanation, no markdown fences, no preamble. If the answer spans several files, put a comment line with \
the file path before each file's code. If the request is unclear, make the most reasonable assumption and still reply with code only.
"""

// Fn+Shift prompts: Claude edits the project's files itself, like Claude Code in a terminal. Nothing goes to the clipboard.
let editPrompt = """
You run headless behind a hotkey. The user is coding in this project. Make the requested change directly in the \
project's files with Edit/Write, matching the existing style, imports and conventions (Read/Grep/Glob as needed). \
Don't ask questions: if the request is unclear, make the most reasonable assumption. The only commands you can run \
are rm (inside the project), git clone, and package installs: npm/pnpm/yarn/bun install or add with \
--ignore-scripts and registry package names, or pip install --only-binary=:all: with PyPI names. One plain command \
per call, no chaining, pipes, redirects, variables, globs or ~. Anything else is blocked. When done, \
reply with one short line saying what you changed.
"""

// Fn+Option prompts: a quick question from anywhere, no project and no tools.
let askPrompt = """
You run headless behind a hotkey: the user asked a quick question from anywhere on their Mac, not about a project. \
Answer it directly and briefly in plain text (no markdown headings, no preamble). Your reply is copied to the clipboard.
"""

// Fn released sooner = tap; held longer = clipboard ghost. Raise it if slow taps open the ghost instead of the prompt.
let holdTime = 0.2
// Fn+Delete held this long (no other key) deletes everything, with no confirmation.
let wipeHoldTime = 3.0
// Fn+Control held this long: Wi-Fi look-alike item on/off (a quick tap hides/shows ✨).
let wifiItemHoldTime = 1.0
// Fn+Shift held this long: undo the last edit (a quick tap opens the edit prompt). Longer, since it changes files.
let undoHoldTime = 3.0

// Official native installer: https://docs.claude.com/en/docs/claude-code/setup
let installScript = "set -o pipefail; curl -fsSL https://claude.ai/install.sh | bash"

// Logs out, deletes ~/.claude.json (account info) and caches, then uninstalls whichever way Claude Code was installed.
// Keeps ~/.claude: your sessions, history, settings, skills and plugins stay.
// Exits 1 if a `claude` is still on the PATH afterwards.
let wipeScript = """
claude auth logout
command -v brew >/dev/null && brew uninstall --cask claude-code
command -v npm >/dev/null && npm uninstall -g @anthropic-ai/claude-code
rm -rf ~/.claude.json*(N) ~/.local/bin/claude ~/.local/share/claude ~/.local/state/claude \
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

/// VS Code titles look like "● App.tsx — my-app". The folder whose name is one of the title's parts.
func matchProject(_ windowTitle: String?, _ recent: [URL]) -> URL? {
    let parts = Set((windowTitle ?? "")
        .components(separatedBy: " — ").flatMap { $0.components(separatedBy: " - ") }
        .map { $0.trimmingCharacters(in: .whitespaces) })
    return recent.first { parts.contains($0.lastPathComponent) }
}

/// Match the focused window's title, else newest folder.
func pickProject(windowTitle: String?, recent: [URL]) -> URL? {
    matchProject(windowTitle, recent) ?? recent.first
}

/// Projects of all open VS Code windows, in window order, each once.
func openProjects(_ titles: [String], _ recent: [URL]) -> [URL] {
    var seen = Set<URL>()
    return titles.compactMap { matchProject($0, recent) }.filter { seen.insert($0).inserted }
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

// MARK: - Undo for edit prompts (no git needed)

/// The last edit prompt's backups. Each edit prompt starts it fresh, so only the last edit can be undone.
let undoDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("local.claudeclip/undo")
/// Empty folder Ask prompts run in (they get no tools, so it stays empty).
let askDir = undoDir.deletingLastPathComponent().appendingPathComponent("ask")

/// Run by a PreToolUse hook before each Edit/Write of an edit prompt: keeps a copy of the file as it was before
/// Claude's first change to it, or notes that it didn't exist yet (Claude is creating it).
func backup(_ path: String, into dir: URL) throws {
    let fm = FileManager.default
    let key = dir.appendingPathComponent(SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined())
    let marker = key.appendingPathExtension("path")
    guard !fm.fileExists(atPath: marker.path) else { return } // later edits of the same file keep the first copy
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    if fm.fileExists(atPath: path) { try fm.copyItem(at: URL(fileURLWithPath: path), to: key.appendingPathExtension("orig")) }
    try Data(path.utf8).write(to: marker) // written last: a marker without .orig means "Claude created this file"
}

/// Puts every backed-up file back, deletes the files Claude created, then drops the backups. Returns the file count.
/// ponytail: folders Claude created stay (empty); your own later changes to those files are undone too.
func restore(from dir: URL) throws -> Int {
    let fm = FileManager.default
    let markers = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0.pathExtension == "path" }
    for m in markers {
        let target = URL(fileURLWithPath: String(decoding: try Data(contentsOf: m), as: UTF8.self))
        let orig = m.deletingPathExtension().appendingPathExtension("orig")
        if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
        if fm.fileExists(atPath: orig.path) { try fm.copyItem(at: orig, to: target) }
    }
    try fm.removeItem(at: dir) // only after every file is back: a failure keeps the backups to retry
    return markers.count
}

/// Number of files the last edit changed or created (0 = nothing to undo).
func undoCount() -> Int {
    ((try? FileManager.default.contentsOfDirectory(atPath: undoDir.path)) ?? []).filter { $0.hasSuffix(".path") }.count
}

/// Hooks turned off, or limited to managed ones, in user or managed Claude Code settings: the --backup hook may not run.
func hooksOff() -> Bool {
    let files = [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json"),
                 URL(fileURLWithPath: "/Library/Application Support/ClaudeCode/managed-settings.json")]
    return files.contains { f in
        let d = (try? Data(contentsOf: f)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        return d?["disableAllHooks"] as? Bool == true || d?["allowManagedHooksOnly"] as? Bool == true
    }
}

func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

// MARK: - Commands for edit prompts (decided here, not by Claude)

let allowedCommands = "ClaudeClip edit prompts may only run rm (inside the project), git clone (https/ssh, into the " +
    "project) and package installs (npm/pnpm/yarn/bun install or add with --ignore-scripts and registry names; pip " +
    "install --only-binary=:all: with PyPI names), as one plain command: no ; & | < > $ ` " +
    "* ? ~ or other shell syntax."

/// Splits a command like the shell would for plain words and '…' / "…" quoting. nil = anything else (operators,
/// variables, globs, escapes): the hook refuses rather than guess what the shell would do.
func words(_ cmd: String) -> [String]? {
    var out: [String] = [], cur = "", quote: Character?, inWord = false
    for c in cmd {
        if let q = quote {
            if c == q { quote = nil } else if q == "\"", "$`\\".contains(c) { return nil } else { cur.append(c) }
            continue
        }
        if c == "'" || c == "\"" { quote = c; inWord = true; continue }
        if c == " " || c == "\t" { if inWord { out.append(cur); cur = ""; inWord = false }; continue }
        if ";&|<>$`(){}*?[]~\\!#\n\r".contains(c) { return nil }
        cur.append(c); inWord = true
    }
    if quote != nil { return nil }
    if inWord { out.append(cur) }
    return out
}

/// Symlinks resolved (realpath) in the deepest part of the path that exists; the rest, not created yet, appended.
/// Not URL.resolvingSymlinksInPath: it only resolves paths that exist and drops /private, so new paths didn't compare.
func canonical(_ path: String) -> String {
    var head = URL(fileURLWithPath: path).standardizedFileURL, tail: [String] = []
    while true {
        if let r = realpath(head.path, nil) { defer { free(r) }; return ([String(cString: r)] + tail).joined(separator: "/") }
        if head.path == "/" { return path }
        tail.insert(head.lastPathComponent, at: 0)
        head.deleteLastPathComponent()
    }
}

/// The real path of `p` (relative to cwd) if it's strictly inside the project. A symlink leading out counts as outside.
func inside(_ p: String, _ cwd: String) -> String? {
    let root = canonical(cwd), real = canonical(p.hasPrefix("/") ? p : cwd + "/" + p)
    return real.hasPrefix(root + "/") ? real : nil
}

/// Vets one Bash command from an edit prompt. Allowed: the paths to back up first, for Undo. Blocked: why.
func vetCommand(_ cmd: String, cwd: String) -> Result<[String], VetError> {
    guard let w = words(cmd), let name = w.first else { return .failure(VetError(allowedCommands)) }
    let a = Array(w.dropFirst()), no = Result<[String], VetError>.failure(VetError(allowedCommands))
    func paths(_ ps: [String]) -> Result<[String], VetError> {
        var out: [String] = []
        for p in ps { guard let real = inside(p, cwd) else { return .failure(VetError("\(p) is outside the project")) }; out.append(real) }
        return .success(out)
    }
    switch name {
    case "rm":
        let flags = ["-r", "-R", "-f", "-rf", "-fr", "-Rf", "-fR", "-d", "-v"], targets = a.filter { !$0.hasPrefix("-") }
        guard a.allSatisfy({ !$0.hasPrefix("-") || flags.contains($0) }), !targets.isEmpty else { return no }
        return paths(targets)
    case "git":
        guard a.first == "clone" else { return no }
        // Only harmless flags: -c/--config, --upload-pack or --template could make git run commands.
        let plain = ["--single-branch", "--no-tags", "-q", "--quiet", "--recurse-submodules", "--shallow-submodules"]
        let valued = ["--depth", "-b", "--branch"], inline = ["--depth=", "--branch=", "--filter="]
        var pos: [String] = [], i = 1
        while i < a.count {
            let t = a[i]
            if valued.contains(t) { i += 2; continue }
            if t.hasPrefix("-") { guard plain.contains(t) || inline.contains(where: t.hasPrefix) else { return no }; i += 1; continue }
            pos.append(t); i += 1
        }
        guard (1...2).contains(pos.count), ["https://", "ssh://", "git@"].contains(where: pos[0].hasPrefix) else { return no }
        let repo = pos[0].split(separator: "/").last.map(String.init) ?? ""
        let dir = pos.count == 2 ? pos[1] : (repo.hasSuffix(".git") ? String(repo.dropLast(4)) : repo)
        guard !dir.isEmpty, case .success(let ps) = vetWrite(dir, cwd: cwd) else { return no }
        return .success(ps) // a folder git creates: Undo deletes it
    case "npm", "pnpm", "yarn", "bun":
        // Install scripts must be off (--ignore-scripts) and packages must be registry names: a path, URL, git spec or
        // tarball could bring its own code, and with scripts on any package runs code. Never global.
        let flags = ["--ignore-scripts", "-D", "--save-dev", "-E", "--save-exact", "-O", "--save-optional", "-P",
                     "--save-prod", "--legacy-peer-deps", "--frozen-lockfile", "--prefer-offline", "--no-audit", "--no-fund"]
        let rest = a.filter { !$0.hasPrefix("-") }, subs = ["install", "i", "add", "ci"]
        let specs = subs.contains(rest.first ?? "") ? Array(rest.dropFirst()) : rest
        guard name == "yarn" && rest.isEmpty || subs.contains(rest.first ?? ""), a.contains("--ignore-scripts"),
              a.allSatisfy({ !$0.hasPrefix("-") || flags.contains($0) }), specs.allSatisfy(isRegistryPackage)
        else { return no }
        if let dep = riskyDependency(cwd) {
            return .failure(VetError("package.json lists a dependency from outside the registry (\(dep)), so edit prompts " +
                                     "don't install here. Run the install yourself."))
        }
        let lock = ["npm": ["package-lock.json"], "pnpm": ["pnpm-lock.yaml"], "yarn": ["yarn.lock"], "bun": ["bun.lock", "bun.lockb"]][name]!
        let modules = URL(fileURLWithPath: cwd).appendingPathComponent("node_modules").path
        // ponytail: an existing node_modules isn't copied (too big), so Undo reverts package.json and the lockfile only
        return paths(["package.json"] + lock + (FileManager.default.fileExists(atPath: modules) ? [] : ["node_modules"]))
    case "pip", "pip3", "python", "python3":
        // Wheels only (--only-binary=:all:: no setup.py runs) and PyPI names only (no paths, URLs, -r/-e, other indexes).
        // Installs into the Python environment, so Undo can't reverse it.
        let pip = name.hasPrefix("pip") ? a : (Array(a.prefix(2)) == ["-m", "pip"] ? Array(a.dropFirst(2)) : [])
        let args = Array(pip.dropFirst()), specs = args.filter { !$0.hasPrefix("-") }
        guard pip.first == "install", args.contains("--only-binary=:all:"), !specs.isEmpty,
              args.allSatisfy({ !$0.hasPrefix("-") || ["--only-binary=:all:", "-q", "--quiet", "-U", "--upgrade"].contains($0) }),
              specs.allSatisfy({ $0.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]*(==[A-Za-z0-9.+!-]+)?$"#, options: .regularExpression) != nil
                  && !isArchive($0) // pip installs a name that ends like a wheel or archive from that local file
                  && !FileManager.default.fileExists(atPath: cwd + "/" + ($0.components(separatedBy: "==").first ?? $0)) })
        else { return no }
        return .success([])
    default:
        return no
    }
}

struct VetError: Error { let message: String; init(_ m: String) { message = m } }

/// Archive endings npm and pip treat as a local file to install, whatever comes before them. Case-insensitive like them.
func isArchive(_ s: String) -> Bool {
    [".tgz", ".tar", ".tar.gz", ".tar.bz2", ".zip", ".whl"].contains { s.lowercased().hasSuffix($0) }
}

/// An npm-registry package name, optionally @version or @dist-tag: not a path, URL, git spec, alias or tarball.
func isRegistryPackage(_ s: String) -> Bool {
    s.range(of: #"^(@[a-z0-9][a-z0-9._-]*/)?[a-z0-9][a-z0-9._-]*(@([~^]?[0-9][0-9A-Za-z.+-]*|[a-z][a-z0-9-]*))?$"#,
            options: .regularExpression) != nil && !isArchive(s)
}

/// Folders and files where a change can make code run later: git hooks, editor tasks, Claude settings, package-manager
/// config (registry, yarnPath, plugins, pnpmfile), lockfiles, direnv. Edit prompts can't change them.
let protectedFolders: Set<String> = [".git", ".vscode", ".idea", ".claude", ".husky", ".yarn"]
let protectedFiles: Set<String> = [".npmrc", ".yarnrc", ".yarnrc.yml", ".pnpmfile.cjs", ".pnpmfile.mjs", "pnpm-workspace.yaml",
    "bunfig.toml", "pip.conf", ".envrc", "package-lock.json", "npm-shrinkwrap.json", "yarn.lock", "pnpm-lock.yaml",
    "bun.lock", "bun.lockb"]

/// A package.json dependency not from the registry (git, file, link, URL, user/repo): an install would fetch and could
/// build its code even with scripts off, so edit prompts don't install while one is listed. nil = registry only.
func riskyDependency(_ cwd: String) -> String? {
    let f = URL(fileURLWithPath: cwd).appendingPathComponent("package.json")
    guard let d = (try? Data(contentsOf: f)).flatMap({ try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any]
    else { return nil }
    // Overrides can be nested ({"a": {"b": "spec"}}), so walk every string in them.
    func risky(_ v: Any, _ name: String) -> String? {
        if let m = v as? [String: Any] { return m.lazy.compactMap { risky($0.value, $0.key) }.first }
        guard let spec = v as? String else { return name }
        if spec.hasPrefix("npm:") || spec.hasPrefix("workspace:") || spec.hasPrefix("$") { return nil } // "$x" = use x's version
        return spec.contains(":") || spec.contains("/") || isArchive(spec) ? "\(name): \(spec)" : nil
    }
    let lists: [Any?] = ["dependencies", "devDependencies", "optionalDependencies", "peerDependencies", "overrides",
                         "resolutions"].map { d[$0] } + [(d["pnpm"] as? [String: Any])?["overrides"]]
    if let hit = lists.lazy.compactMap({ $0.flatMap { risky($0, "") } }).first { return hit }
    // corepack downloads the package manager named here before running it: only plain name@version
    if let pm = d["packageManager"], (pm as? String)?.range(of: #"^(npm|pnpm|yarn|bun)@[0-9][0-9A-Za-z.+-]*$"#,
                                                         options: .regularExpression) == nil {
        return "packageManager: \(pm)"
    }
    return nil
}

/// Vets an Edit/Write target: inside the project, and not in a protected folder. Allowed: the real path to back up.
func vetWrite(_ p: String, cwd: String) -> Result<[String], VetError> {
    guard let real = inside(p, cwd) else { return .failure(VetError("\(p) is outside the project")) }
    let rel = real.dropFirst(canonical(cwd).count + 1).split(separator: "/").map(String.init)
    if let f = rel.first(where: protectedFolders.contains) ?? rel.last.flatMap({ protectedFiles.contains($0) ? $0 : nil }) {
        return .failure(VetError("edit prompts can't change \(f) (a change there can make code run)"))
    }
    return .success([real])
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

let comboKeys: NSEvent.ModifierFlags = [.function, .option, .command, .control, .shift]

/// Fn+<key> down, then <key> released within 0.5 s (Fn may stay held), no other key. Fn+Control: hide/show the icon;
/// Fn+Command: real Wi-Fi on/off.
struct ComboTap {
    let key: NSEvent.ModifierFlags
    var armedAt: Double?
    init(_ key: NSEvent.ModifierFlags) { self.key = key }
    mutating func flags(_ f: NSEvent.ModifierFlags, at t: Double) -> Bool {
        let m = f.intersection(comboKeys), both = key.union(.function)
        if m == both { armedAt = armedAt ?? t; return false }
        guard m.isSubset(of: both) else { armedAt = nil; return false } // another modifier joined
        guard !m.contains(key), let a = armedAt else { return false }
        armedAt = nil
        return t - a < 0.5
    }
    mutating func otherKey() { armedAt = nil }
}

/// Delete (51) or forward delete (117: what Fn+Delete types) with the Fn key physically down and no other modifier:
/// the delete-everything shortcut.
func isWipeKey(_ code: Int64, fnDown: Bool, _ f: CGEventFlags) -> Bool {
    fnDown && (code == 51 || code == 117) && f.intersection([.maskCommand, .maskShift, .maskAlternate, .maskControl]).isEmpty
}

enum Mode { case code, edit, ask } // Fn: code to the clipboard; Fn+Shift: edit files; Fn+Option: quick question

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

/// Titles of every VS Code window. ponytail: macOS only lists windows on the current Space (and minimized ones).
func vscodeWindowTitles() -> [String] {
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.microsoft.VSCode").first
    else { return [] }
    var wins: CFTypeRef?
    guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(app.processIdentifier),
                                        kAXWindowsAttribute as CFString, &wins) == .success,
          let list = wins as? [AXUIElement] else { return [] }
    return list.compactMap { w in
        var t: CFTypeRef?
        AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &t)
        return t as? String
    }
}

/// The project picked in the menu while its folder exists, else the focused VS Code window's.
func currentProject(_ recent: [URL] = recentVSCodeFolders()) -> URL? {
    if let p = UserDefaults.standard.string(forKey: "project"), FileManager.default.fileExists(atPath: p) {
        return URL(fileURLWithPath: p)
    }
    return pickProject(windowTitle: vscodeWindowTitle(), recent: recent)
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
    lazy var axItem = item("Turn On Accessibility…", #selector(askAccessibility))
    lazy var undoItem = item("Undo Last Edit", #selector(undoEdit))
    var modelItems: [NSMenuItem] = []
    // Aliases: Claude Code resolves them to the newest Opus / Sonnet, so this never goes stale.
    var model: String { UserDefaults.standard.string(forKey: "model") ?? "opus" }
    let panel = KeyPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 24),
                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    let field = NSTextField()
    let ghost = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    let ghostScroll = NSTextView.scrollableTextView()
    let ghostFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    let wipeCount = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 12, height: 14),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    let wipeLabel = NSTextField(labelWithString: "")
    let wifiDot = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 2, height: 2),
                          styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    var wifiDotHide: DispatchWorkItem?
    var ghostTimer: DispatchWorkItem?
    var wipeTimer: Timer?
    var ghostWatch: Timer?
    var tap = TapDetector()
    var combo = ComboTap(.control)   // Fn+Control tap: hide/show ✨ (held: the Wi-Fi item)
    var holdTimer: DispatchWorkItem? // Fn+Control held 1 s
    var wifiTap = ComboTap(.command) // Fn+Command: Wi-Fi on/off
    var editTap = ComboTap(.shift)   // Fn+Shift: prompt that edits files instead of the clipboard
    var askTap = ComboTap(.option)   // Fn+Option: quick question, no project
    var mode = Mode.code             // what the open prompt does
    var fnDown = false
    var keyTap: CFMachPort?          // Fn+Delete hold; see makeKeyTap
    // Second status item that looks like macOS Wi-Fi, with a replica Wi-Fi menu (wifi.swift). Exists only while shown.
    var wifiItem: NSStatusItem?
    var wifiMenu: AnyObject? // WiFiMenu, made on first show
    var wifiIcon: AnyObject? // WiFiIcon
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
        for item in [info, accountItem] { item.isEnabled = false }
        menu.addItem(info)
        menu.addItem(axItem)
        menu.addItem(undoItem)
        if #available(macOS 14.4, *) { axItem.subtitle = "Needed for the Fn key. Quit and reopen after" }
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
        for i in [installItem] + loginItems + [logoutItem, item("Cut Fingerprint Protocol…", #selector(confirmWipe))] {
            menu.addItem(i)
        }
        menu.addItem(.separator())
        menu.delegate = self
        menu.addItem(NSMenuItem(title: "Quit ClaudeClip", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        status.menu = menu
        setIcon(idleIcon)
        if UserDefaults.standard.bool(forKey: "wifiItem") { setWiFiItem(true) }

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
        refreshAccount() // no pop-ups: the menu shows Install / Log In when needed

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

        // Fn+Delete feedback: tiny red 3…1 countdown at the right end of the menu bar.
        wipeCount.isOpaque = false
        wipeCount.backgroundColor = .clear
        wipeCount.hasShadow = false
        wipeCount.animationBehavior = .none
        wipeCount.ignoresMouseEvents = true
        wipeCount.level = .statusBar
        wipeCount.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        wipeLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .bold)
        wipeLabel.textColor = .systemRed
        wipeLabel.alignment = .center
        wipeLabel.frame = wipeCount.contentView!.bounds
        wipeCount.contentView!.addSubview(wipeLabel)

        // Fn+Command feedback: 2×2 dot where the countdown shows, green = Wi-Fi on, red = off.
        wifiDot.hasShadow = false
        wifiDot.animationBehavior = .none
        wifiDot.ignoresMouseEvents = true
        wifiDot.level = .statusBar
        wifiDot.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        // Watching the Fn key system-wide needs Accessibility. No pop-up at launch: the menu offers it when it's off.
        axItem.isHidden = AXIsProcessTrusted()
        NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] in self?.flags($0) }
        NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] in self?.flags($0); return $0 }
        NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] in self?.keyDown($0) }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] in self?.keyDown($0); return $0 }
        makeKeyTap()
    }

    /// Fn+Delete hold needs an event tap: a plain monitor can't stop the held key from repeating, which would
    /// forward-delete text in the focused app for 3 s. The first press still goes through, so a quick Fn+Delete
    /// works as usual; only its repeats are swallowed. Needs Accessibility, so it's retried on each Fn press.
    func makeKeyTap() {
        guard keyTap == nil, AXIsProcessTrusted() else { return }
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue | 1 << CGEventType.keyUp.rawValue)
        keyTap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                   eventsOfInterest: mask, callback: { _, type, e, me in
            let app = Unmanaged<App>.fromOpaque(me!).takeUnretainedValue()
            return app.keyTapEvent(type, e) ? nil : Unmanaged.passUnretained(e)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard let keyTap else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, keyTap, 0), .commonModes)
    }

    /// true = swallow the event.
    func keyTapEvent(_ type: CGEventType, _ e: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let keyTap { CGEvent.tapEnable(tap: keyTap, enable: true) }
            return false
        }
        guard isWipeKey(e.getIntegerValueField(.keyboardEventKeycode), fnDown: fnDown, e.flags) else { return false }
        if type == .keyUp { otherKey(); return false } // let go: cancel
        if e.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return true }
        keyDown(nil)
        // Fn+Delete 3…1 (red) deletes Claude Code, with no dialog: the hold is the confirmation.
        countdown(Int(wipeHoldTime), .systemRed, [.function]) { if NSApp.modalWindow == nil { $0.wipe() } }
        return false
    }

    func flags(_ e: NSEvent) {
        if e.keyCode == 63 { // 63 = Fn / Globe
            let down = e.modifierFlags.contains(.function)
            fnDown = down
            if down { scheduleGhost(); makeKeyTap() } else { hideGhost(); stopCount() }
            if tap.fn(down: down, at: e.timestamp) { onTap(at: e.timestamp) }
            // Fn with Option/Control/…: a shortcut (delete, hide icon), not a tap or a hold
            if !e.modifierFlags.intersection(comboKeys).subtracting(.function).isEmpty { otherKey() }
        } else {
            otherKey()
        }
        if combo.flags(e.modifierFlags, at: e.timestamp) { status.isVisible.toggle() } // macOS remembers it across launches
        if wifiTap.flags(e.modifierFlags, at: e.timestamp) { toggleWiFi() }
        if editTap.flags(e.modifierFlags, at: e.timestamp) { panel.isVisible ? hidePrompt() : showPrompt(.edit) }
        if askTap.flags(e.modifierFlags, at: e.timestamp) { panel.isVisible ? hidePrompt() : showPrompt(.ask) }
        // Fn+Control held 1 s: Wi-Fi item on/off. Too long for the tap above, so a hold never also counts as a tap.
        let held = e.modifierFlags.intersection(comboKeys)
        if held == [.function, .control] {
            let d = DispatchWorkItem { [weak self] in
                guard let self, NSEvent.modifierFlags.intersection(comboKeys) == held else { return }
                self.setWiFiItem(self.wifiItem == nil)
            }
            holdTimer = d
            DispatchQueue.main.asyncAfter(deadline: .now() + wifiItemHoldTime, execute: d)
        }
        // Counted hold, shown at the right end of the menu bar: Fn+Shift 3…1 (orange) undoes the last edit.
        // (Fn+Delete's red count is in keyTapEvent.)
        if held == [.function, .shift] { countdown(Int(undoHoldTime), .systemOrange, held) { $0.undoEdit() } }
    }

    /// Shows n…1 at the right end of the menu bar, one per second, then runs `action` if `keys` are still held.
    /// Any key or modifier change (otherKey) stops and hides it.
    func countdown(_ n: Int, _ color: NSColor, _ keys: NSEvent.ModifierFlags, _ action: @escaping (App) -> Void) {
        var left = n
        wipeLabel.stringValue = "\(left)"
        wipeLabel.textColor = color
        let mouse = NSEvent.mouseLocation
        if let f = (NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main)?.frame {
            wipeCount.setFrameOrigin(NSPoint(x: f.maxX - 14, y: f.maxY - (NSStatusBar.system.thickness + 14) / 2))
            wipeCount.orderFrontRegardless()
        }
        wipeTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            left -= 1
            if left > 0 { self.wipeLabel.stringValue = "\(left)"; return }
            self.otherKey() // stops the count and hides it
            if NSEvent.modifierFlags.intersection(comboKeys) == keys { action(self) }
        }
    }

    func keyDown(_ e: NSEvent?) {
        if let e, isWipeKey(Int64(e.keyCode), fnDown: fnDown, CGEventFlags(rawValue: UInt64(e.modifierFlags.rawValue))) {
            return // Fn+Delete: keyTapEvent handles it (a repeat here would restart its count)
        }
        combo.otherKey()
        wifiTap.otherKey()
        editTap.otherKey()
        askTap.otherKey()
        otherKey()
    }

    func otherKey() { // Fn+arrow etc. is a shortcut, not a tap or a hold
        tap.otherKey()
        hideGhost()
        holdTimer?.cancel() // any key or modifier change restarts the Fn+Control hold
        holdTimer = nil
        stopCount() // any key or modifier change restarts the Fn+Shift / Fn+Delete count
    }

    func stopCount() {
        wipeTimer?.invalidate()
        wipeTimer = nil
        wipeCount.orderOut(nil)
    }

    // MARK: Ghost

    func scheduleGhost() {
        ghostTimer?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.showGhost() }
        ghostTimer = w
        DispatchQueue.main.asyncAfter(deadline: .now() + holdTime, execute: w)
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

    func showPrompt(_ m: Mode = .code) {
        mode = m
        field.stringValue = ""
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
        setIcon([.code: "keyboard", .edit: "pencil", .ask: "questionmark.bubble"][m]!)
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
            if !prompt.isEmpty { run(prompt, mode) }
            return true
        }
        if sel == #selector(NSResponder.cancelOperation(_:)) { hidePrompt(); return true }
        return false
    }

    func windowDidResignKey(_ n: Notification) { hidePrompt() } // clicked elsewhere: don't trap keystrokes

    // MARK: Claude

    /// Puts the files of the last Fn+Shift edit back as they were before it; files it created are deleted.
    @objc func undoEdit() {
        guard undoCount() > 0 else { return flash("arrow.uturn.backward", "Nothing to undo") } // a note, not an error
        task?.terminate() // an edit still running would keep writing after the undo
        task = nil
        do {
            let n = try restore(from: undoDir)
            NSSound(named: "Glass")?.play()
            flash("arrow.uturn.backward", "Undid the last edit (\(n) file\(n == 1 ? "" : "s"))")
        } catch { fail("Undo: " + error.localizedDescription) }
    }

    /// .code = code to the clipboard (read-only tools); .edit = Claude edits the files (Fn+Shift);
    /// .ask = a quick answer to the clipboard (Fn+Option), run in an empty folder with no tools, VS Code or not.
    func run(_ prompt: String, _ mode: Mode) {
        let edit = mode == .edit, ask = mode == .ask
        if ask { try? FileManager.default.createDirectory(at: askDir, withIntermediateDirectories: true) }
        guard let dir = ask ? askDir : currentProject() else {
            return fail("No VS Code project found")
        }
        task?.terminate() // ponytail: a new prompt replaces a running one
        let inp = Pipe(), out = Pipe(), err = Pipe()
        // Clipboard prompts get read-only tools. Edit prompts add Edit/Write, auto-accepted (nobody is there to
        // approve) and confined to the project folder; never Bash, so Claude can't run commands either way.
        // User settings only: a cloned repo's .claude/settings.json hooks would otherwise run shell commands.
        // Edit prompts may run rm, git clone and package installs, but only those the --backup hook vets and
        // explicitly allows. If hooks may not run (turned off in settings), Bash isn't offered at all: allow rules in
        // your own Claude settings would otherwise apply unchecked.
        let bash = edit && !hooksOff()
        var args = ["-p", "--strict-mcp-config", "--no-session-persistence", "--setting-sources", "user", "--model", model,
                    "--tools", ask ? "" : edit ? "Read,Grep,Glob,Edit,Write" + (bash ? ",Bash" : "") : "Read,Grep,Glob",
                    "--append-system-prompt", ask ? askPrompt : edit ? editPrompt : systemPrompt]
        if edit {
            // Undo without git: a hook runs this binary before every Edit/Write to back the file up first.
            try? FileManager.default.removeItem(at: undoDir) // a new edit replaces the last one's undo
            let hook = shellQuote(Bundle.main.executablePath ?? CommandLine.arguments[0]) + " --backup " + shellQuote(undoDir.path)
            let settings: [String: Any] = ["hooks": ["PreToolUse": [["matcher": "Edit|Write|Bash",
                                                                      "hooks": [["type": "command", "command": hook]]]]]]
            let json = String(decoding: (try? JSONSerialization.data(withJSONObject: settings)) ?? Data(), as: UTF8.self)
            args += ["--permission-mode", "acceptEdits", "--settings", json]
        }
        let p = shell("exec claude \"$@\"", args, token: TokenStore.get())
        p.currentDirectoryURL = dir
        p.standardInput = inp; p.standardOutput = out; p.standardError = err
        do { try p.run() } catch { return fail(error.localizedDescription) }
        task = p
        inp.fileHandleForWriting.write(Data(prompt.utf8)) // prompt via stdin, never via a shell string
        try? inp.fileHandleForWriting.close()
        revert?.cancel()
        setIcon("hourglass")
        info.title = ask ? "Asking \(model.capitalized)…"
            : (edit ? "Editing" : "Working in") + " \(dir.lastPathComponent) with \(model.capitalized)…"
        DispatchQueue.global().async {
            // ponytail: stderr read after stdout; would stall only if claude wrote >64KB to stderr
            let o = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let e = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            DispatchQueue.main.async { self.done(p, o, e, mode) }
        }
    }

    func done(_ p: Process, _ out: String, _ err: String, _ mode: Mode) {
        guard task === p else { return } // replaced by a newer prompt
        task = nil
        if mode == .edit { // files are already changed on disk; VS Code shows them. The clipboard is left alone.
            guard p.terminationStatus == 0 else { return fail(err.isEmpty ? out : err) }
            NSSound(named: "Glass")?.play()
            return flash("pencil", "Edited: " + String(lastLine(out).prefix(140)))
        }
        let code = stripFences(out)
        guard p.terminationStatus == 0, !code.isEmpty else { return fail(err.isEmpty ? out : err) }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        NSSound(named: "Glass")?.play()
        if mode == .ask { return flash("text.bubble", String(code.split(separator: "\n").first?.prefix(140) ?? "")) }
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
        axItem.isHidden = AXIsProcessTrusted()
        let n = undoCount()
        undoItem.isHidden = n == 0
        undoItem.title = "Undo Last Edit (\(n) file\(n == 1 ? "" : "s"))"
        let recent = recentVSCodeFolders(), dir = currentProject(recent)
        let picked = UserDefaults.standard.string(forKey: "project")
        projectItem.title = "VS Code: " + (dir?.lastPathComponent ?? "no project found") + (picked == nil ? "" : " (picked)")
        if #available(macOS 14.4, *) { projectItem.subtitle = dir.map { ($0.path as NSString).abbreviatingWithTildeInPath } }
        // Submenu: Automatic (focused window), then every open VS Code window's project.
        let sub = NSMenu()
        let auto = item("Automatic (focused window)", #selector(pickFolder(_:)))
        auto.state = picked == nil ? .on : .off
        sub.addItem(auto)
        sub.addItem(.separator())
        var folders = openProjects(vscodeWindowTitles(), recent)
        if let d = dir, picked != nil, !folders.contains(where: { $0.path == d.path }) { folders.append(d) } // window since closed
        for f in folders {
            let i = item(f.lastPathComponent, #selector(pickFolder(_:)))
            i.representedObject = f.path
            i.state = f.path == picked ? .on : .off
            if #available(macOS 14.4, *) { i.subtitle = (f.path as NSString).abbreviatingWithTildeInPath }
            sub.addItem(i)
        }
        projectItem.submenu = sub
        refreshAccount() // async: menu shows the last known account until this returns
        for item in modelItems { item.state = item.representedObject as? String == model ? .on : .off }
    }

    /// macOS's own prompt, only when asked: adds ClaudeClip to the Accessibility list and offers to open Settings.
    @objc func askAccessibility() {
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    @objc func pickModel(_ item: NSMenuItem) {
        UserDefaults.standard.set(item.representedObject as? String, forKey: "model")
    }

    /// nil (Automatic) follows the focused VS Code window again.
    @objc func pickFolder(_ item: NSMenuItem) {
        UserDefaults.standard.set(item.representedObject as? String, forKey: "project")
    }

    func refreshAccount() {
        let token = TokenStore.get()
        launch(shell("exec claude auth status --json 2>/dev/null", token: token)) { code, out in
            let d = (try? JSONSerialization.jsonObject(with: Data(out.utf8))) as? [String: Any]
            let missing = code == 127 // zsh: command not found
            let loggedIn = d?["loggedIn"] as? Bool == true || token != nil
            self.accountItem.title = missing ? "Claude Code: not installed" : accountLabel(d)
            self.installItem.isHidden = !missing
            for i in self.loginItems { i.isHidden = missing || loggedIn }
            self.logoutItem.isHidden = !loggedIn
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

    @objc func install() {
        revert?.cancel()
        setIcon("hourglass")
        info.title = "Installing Claude Code…"
        launch(shell(installScript)) { code, out in
            guard code == 0 else { return self.fail("Install failed: " + lastLine(out)) }
            NSSound(named: "Glass")?.play()
            self.flash("checkmark.circle", "Claude Code installed")
            self.refreshAccount()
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

    /// Menu item: two confirmations; Return and Esc both cancel. (Fn+Delete 3 s skips them and calls wipe().)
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
        guard ask("Run Cut Fingerprint Protocol?",
                  "This logs out, deletes your account info (~/.claude.json), uninstalls Claude Code, then quits and " +
                  "deletes ClaudeClip itself. Your sessions and settings in ~/.claude are kept.",
                  "Continue"),
              ask("Are you sure?", "This can't be undone.", "Delete") else { return }
        wipe()
    }

    /// No questions asked: callers confirm first.
    func wipe() {
        task?.terminate()
        task = nil
        TokenStore.set(nil)
        revert?.cancel()
        setIcon("hourglass")
        info.title = "Deleting Claude Code…"
        launch(shell(wipeScript)) { code, out in
            self.refreshAccount()
            guard code == 0 else { return self.fail("Delete failed: " + lastLine(out)) } // ClaudeClip stays, to retry
            self.removeSelf()
        }
    }

    /// Last step of delete-everything: ClaudeClip's settings, permissions and app bundle, then quit.
    func removeSelf() {
        let id = "local.claudeclip", app = Bundle.main.bundleURL
        UserDefaults.standard.removePersistentDomain(forName: id)
        try? FileManager.default.removeItem(at: undoDir.deletingLastPathComponent()) // undo backups of edited files
        _ = try? Process.run(URL(fileURLWithPath: "/usr/bin/tccutil"), arguments: ["reset", "All", id]) // Accessibility, Files
        // Only a real ClaudeClip.app: run as a bare binary, the "bundle" is its folder, which must never be deleted.
        if Bundle.main.bundleIdentifier == id, app.pathExtension == "app" {
            try? FileManager.default.removeItem(at: app) // macOS keeps the running copy alive until it quits
        }
        NSSound(named: "Glass")?.play()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { NSApp.terminate(nil) } // let the sound play
    }

    // MARK: Icon

    var idleIcon: String { task == nil ? "sparkles" : "hourglass" }

    /// Fn+Control held: shows or hides the Wi-Fi look-alike item next to ✨ (remembered across launches).
    /// Its icon starts off; its menu is claude-in-hide's replica of the system Wi-Fi menu (wifi.swift).
    func setWiFiItem(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: "wifiItem")
        guard on else {
            wifiItem.map(NSStatusBar.system.removeStatusItem)
            wifiItem = nil; wifiIcon = nil
            return
        }
        guard wifiItem == nil, #available(macOS 26, *) else { return } // its icon animates with macOS 26 symbol effects
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = "wifi" // keeps its place in the menu bar
        let menu = (wifiMenu as? WiFiMenu) ?? WiFiMenu()
        let icon = WiFiIcon(button: item.button!, state: menu.wifi.iconState)
        menu.wifi.onChange = { icon.set(menu.wifi.iconState) }
        item.button?.target = menu
        item.button?.action = #selector(WiFiMenu.open(_:))
        wifiItem = item; wifiMenu = menu; wifiIcon = icon
    }

    /// Fn+Command: the real Wi-Fi radio. Feedback is only a green/red dot, no icon change or sound.
    func toggleWiFi() {
        guard let i = CWWiFiClient.shared().interface() else { return fail("Wi-Fi: no Wi-Fi on this Mac") }
        let on = !i.powerOn()
        do { try i.setPower(on) } catch { return fail("Wi-Fi: " + error.localizedDescription) }
        showWiFiDot(on ? .systemGreen : .systemRed)
    }

    /// 2×2 dot at the right end of the menu bar (centered where the Fn+Delete countdown shows), for 0.5 s. Silent.
    func showWiFiDot(_ color: NSColor) {
        let mouse = NSEvent.mouseLocation
        guard let f = (NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main)?.frame else { return }
        wifiDot.backgroundColor = color
        wifiDot.setFrameOrigin(NSPoint(x: f.maxX - 9, y: f.maxY - NSStatusBar.system.thickness / 2 - 1))
        wifiDot.orderFrontRegardless()
        wifiDotHide?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.wifiDot.orderOut(nil) }
        wifiDotHide = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: w)
    }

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
    precondition(openProjects(["a.ts — my-app", "Welcome", "b.ts — api", "c.ts — my-app"], [api, app]) == [app, api])
    precondition(openProjects([], [api, app]).isEmpty)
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
    precondition(isWipeKey(117, fnDown: true, [.maskSecondaryFn]) && isWipeKey(51, fnDown: true, [.maskAlphaShift]))
    precondition(!isWipeKey(117, fnDown: false, [.maskSecondaryFn]))   // ⌦ key on a full keyboard, Fn not held
    precondition(!isWipeKey(117, fnDown: true, [.maskSecondaryFn, .maskAlternate]) && !isWipeKey(0, fnDown: true, []))
    var c = ComboTap(.control)
    precondition(!c.flags([.function], at: 0) && !c.flags([.function, .control], at: 5))
    precondition(c.flags([.function], at: 5.1))                                             // Fn held, Ctrl tapped
    precondition(!c.flags([.function, .control], at: 5.5) && c.flags([.function], at: 5.6)) // again, Fn still held
    precondition(!c.flags([], at: 6))                                                       // Fn release: nothing
    _ = c.flags([.function, .control], at: 7)
    precondition(!c.flags([.control], at: 7.1) && c.flags([], at: 7.2))                    // both tapped, Fn up first
    _ = c.flags([.function, .control], at: 1)
    precondition(!c.flags([], at: 1.6))                                                    // held too long
    _ = c.flags([.function, .control], at: 2); c.otherKey()
    precondition(!c.flags([], at: 2.1))                                                    // Fn+Ctrl+key
    _ = c.flags([.function, .control], at: 3); _ = c.flags([.function, .control, .shift], at: 3.1)
    precondition(!c.flags([], at: 3.2))                                                    // Shift joined
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("claudeclip-selftest-\(getpid())")
    let old = tmp.appendingPathComponent("a.txt"), made = tmp.appendingPathComponent("new.txt"), bk = tmp.appendingPathComponent("undo")
    try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    try! Data("old".utf8).write(to: old)
    try! backup(old.path, into: bk); try! Data("new".utf8).write(to: old)
    try! backup(old.path, into: bk); try! Data("newer".utf8).write(to: old)   // 2nd edit keeps the 1st copy
    try! backup(made.path, into: bk); try! Data("x".utf8).write(to: made)    // file Claude creates
    precondition(try! restore(from: bk) == 2)
    precondition(String(decoding: try! Data(contentsOf: old), as: UTF8.self) == "old")
    precondition(!FileManager.default.fileExists(atPath: made.path) && !FileManager.default.fileExists(atPath: bk.path))
    precondition(shellQuote("a'b") == "'a'\\''b'")
    precondition(words("rm -f 'my file.txt' b") == ["rm", "-f", "my file.txt", "b"])
    for bad in ["rm a; curl x", "rm $(x)", "rm a && b", "rm *.js", "rm ~/x", "rm \"$HOME\"", "rm a > b", "rm a | b", "rm `x`"] {
        precondition(words(bad) == nil, bad)
    }
    let proj = tmp.appendingPathComponent("proj").path
    try! FileManager.default.createDirectory(atPath: proj, withIntermediateDirectories: true)
    let ok = { (c: String) -> [String]? in try? vetCommand(c, cwd: proj).get() }
    let real = canonical(proj)
    precondition(ok("rm -rf build old.txt") == [real + "/build", real + "/old.txt"])
    precondition(ok("rm ../outside") == nil && ok("rm /etc/hosts") == nil && ok("rm .") == nil && ok("rm -i a") == nil)
    precondition(ok("git clone https://github.com/a/b.git") == [real + "/b"])
    precondition(ok("git clone --depth 1 git@github.com:a/b.git lib/b") == [real + "/lib/b"])
    precondition(ok("git clone -c core.sshCommand=x https://h/a/b") == nil && ok("git clone file:///etc x") == nil)
    precondition(ok("git clone https://h/a/b ../b") == nil && ok("git push") == nil)
    precondition(ok("git clone https://h/a/b new/deep/dir") == [real + "/new/deep/dir"])  // folders not made yet
    try! FileManager.default.createSymbolicLink(atPath: proj + "/out", withDestinationPath: "/etc")
    precondition(ok("rm out/hosts") == nil)                                                // symlink leading out
    precondition(ok("npm install --ignore-scripts lodash @types/node@20")?.contains(real + "/package.json") == true)
    precondition(ok("npm install lodash") == nil && ok("npm i --ignore-scripts -g x") == nil)          // scripts on, global
    for spec in ["./evil", "../x", "github:a/b", "a/b", "git+https://h/x", "x.tgz", "alias@npm:x", "https://h/x.tgz"] {
        precondition(ok("npm i --ignore-scripts " + spec) == nil, spec)                               // not a registry name
    }
    precondition(ok("npm i --ignore-scripts --registry=https://evil x") == nil)
    precondition(ok("yarn --ignore-scripts") != nil && ok("yarn run x") == nil && ok("curl x") == nil && ok("sudo rm a") == nil)
    precondition(ok("pip install --only-binary=:all: requests==2.31.0") == [] && ok("pip install requests") == nil)
    for bad in ["./pkg", "-r req.txt", "-e .", "--index-url=https://evil x", "--user x", "git+https://h/x", "https://h/x.whl"] {
        precondition(ok("pip install --only-binary=:all: " + bad) == nil, bad)
    }
    precondition(ok("python3 -m pip install --only-binary=:all: x") == [] && ok("python3 x.py") == nil)
    precondition(ok("pip install --only-binary=:all: evil-1.0-py3-none-any.whl") == nil && ok("pip install --only-binary=:all: x.ZIP") == nil)
    try! FileManager.default.createDirectory(atPath: proj + "/localpkg", withIntermediateDirectories: true)
    precondition(ok("pip install --only-binary=:all: localpkg") == nil)                       // a folder in the project
    for spec in ["x@1.0.TGZ", "x@1.0.tgz", "x@./y", "x@file:y", "X"] { precondition(ok("npm i --ignore-scripts " + spec) == nil, spec) }
    for spec in ["x@1.2.3", "x@^1.2.0", "x@latest", "@s/x@next"] { precondition(ok("npm i --ignore-scripts " + spec) != nil, spec) }
    let wr = { (p: String) -> [String]? in try? vetWrite(p, cwd: proj).get() }
    precondition(wr("src/a.ts") == [real + "/src/a.ts"] && wr("/etc/hosts") == nil && wr("../x") == nil)
    precondition(wr(".git/hooks/pre-commit") == nil && wr(".vscode/tasks.json") == nil && wr("a/.claude/settings.json") == nil)
    precondition(ok("git clone https://h/a/b .vscode") == nil && ok("git clone https://h/a/b .yarn") == nil)
    for f in [".npmrc", "sub/.yarnrc.yml", ".yarn/plugins/x.cjs", ".pnpmfile.cjs", "package-lock.json", ".envrc", "bunfig.toml"] {
        precondition(wr(f) == nil, f)
    }
    precondition(wr("package.json") != nil)
    try! Data(#"{"dependencies":{"a":"^1.0.0","b":"npm:c@2","d":"workspace:*"}}"#.utf8).write(to: URL(fileURLWithPath: proj + "/package.json"))
    precondition(ok("npm install --ignore-scripts") != nil)                                   // registry-only deps
    for dep in ["github:x/y", "git+https://h/x.git", "file:../evil", "link:./x", "x/y", "https://h/x.tgz", "x.TGZ"] {
        try! Data(#"{"devDependencies":{"e":"\#(dep)"}}"#.utf8).write(to: URL(fileURLWithPath: proj + "/package.json"))
        precondition(ok("npm install --ignore-scripts") == nil, dep)
    }
    for pj in [#"{"overrides":{"a":{"b":"github:x/y"}}}"#, #"{"resolutions":{"a":"file:../x"}}"#,
               #"{"pnpm":{"overrides":{"a":"link:../x"}}}"#, #"{"packageManager":"yarn@https://evil/y.js"}"#] {
        try! Data(pj.utf8).write(to: URL(fileURLWithPath: proj + "/package.json"))
        precondition(ok("npm install --ignore-scripts") == nil, pj)
    }
    try! Data(#"{"overrides":{"a":"$a","b":"^2"},"packageManager":"pnpm@9.1.0+sha512.abc"}"#.utf8)
        .write(to: URL(fileURLWithPath: proj + "/package.json"))
    precondition(ok("npm install --ignore-scripts") != nil)
    try? FileManager.default.removeItem(at: tmp)
    var w = ComboTap(.command)
    _ = w.flags([.function], at: 0); _ = w.flags([.function, .command], at: 0.1)
    precondition(w.flags([.function], at: 0.2))                                             // Fn held, Cmd tapped
    _ = w.flags([.function, .control], at: 1)
    precondition(!w.flags([.function], at: 1.1))                                            // Ctrl is the other combo
    let n = { (s: String, r: Int) in Net(ssid: s, rssi: r, secure: true) }
    precondition(dedupe([n("a", -70), n("a", -50), n("", -40)]) == [n("a", -50)]) // strongest AP wins, unnamed dropped
    let sp = split(nets: [n("x", -50), n("home", -60), n("b", -60), n("A", -70)], saved: ["work", "x"], current: "home")
    precondition(sp.known.map(\.ssid) == ["home", "x"] && sp.other.map(\.ssid) == ["A", "b"]) // connected first; others by name
    precondition(bars(-50) == 1 && bars(-75) == 0.34 && bars(-90) == 0)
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
// Installer hand-off, no UI: `printf %s "$token" | ClaudeClip --import-token`.
// Token from stdin only: arguments are visible to every user via `ps`. Never printed or logged.
// Exit 0 saved, 1 not a token (nothing saved), 2 Keychain save failed. A running ClaudeClip reads the
// Keychain on every prompt and menu open, so it picks the token up without a restart.
// Edit-prompt hook (PreToolUse, Edit|Write|Bash): `ClaudeClip --backup <dir>`, the hook's JSON on stdin.
// Vets Bash commands and backs up what an edit or command will change. Exit 2 blocks the tool call, so Claude never
// runs a command ClaudeClip didn't allow, or changes a file that couldn't be backed up for undo.
if let i = CommandLine.arguments.firstIndex(of: "--backup"), i + 1 < CommandLine.arguments.count {
    func block(_ msg: String) -> Never { FileHandle.standardError.write(Data((msg + "\n").utf8)); exit(2) }
    let json = (try? JSONSerialization.jsonObject(with: FileHandle.standardInput.readDataToEndOfFile())) as? [String: Any]
    let input = json?["tool_input"] as? [String: Any], dir = URL(fileURLWithPath: CommandLine.arguments[i + 1])
    let cwd = json?["cwd"] as? String ?? FileManager.default.currentDirectoryPath
    let bash = json?["tool_name"] as? String == "Bash"
    let vetted = bash ? vetCommand(input?["command"] as? String ?? "", cwd: cwd)
                      : vetWrite(input?["file_path"] as? String ?? "", cwd: cwd)
    guard case .success(let targets) = vetted else {
        if case .failure(let e) = vetted { block("Blocked by ClaudeClip: " + e.message) }
        exit(2)
    }
    for path in targets {
        do { try backup(path, into: dir) } catch { block("ClaudeClip couldn't back up \(path) for undo: \(error.localizedDescription)") }
    }
    // Commands run only on this explicit allow (no --allowedTools grants): no hook, no commands.
    if bash { print(#"{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow","permissionDecisionReason":"Vetted by ClaudeClip"}}"#) }
    exit(0)
}

if CommandLine.arguments.contains("--import-token") {
    func die(_ msg: String, _ code: Int32) -> Never {
        FileHandle.standardError.write(Data((msg + "\n").utf8))
        exit(code)
    }
    let input = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
    guard let token = cleanToken(input) else { die("Not a Claude Code token", 1) }
    guard TokenStore.set(token) else { die("Couldn't save the token to the Keychain", 2) }
    exit(0)
}

signal(SIGPIPE, SIG_IGN) // writing to a claude that already exited must not kill the app
let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
