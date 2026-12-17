// Wi-Fi look-alike menu for the second status item (Fn+Control hold): same layout as the system Wi-Fi menu, live data.
// Ported from claude-in-hide. macOS hides network names (SSIDs) from apps without Location permission, so the app
// asks for it once, the first time the menu opens (never at launch).
import Cocoa
import CoreWLAN
import CoreLocation
import Symbols

struct Net: Equatable {
    let ssid: String
    let rssi: Int
    let secure: Bool
}

/// Strongest entry per SSID (one network has many access points), unnamed ones dropped.
func dedupe(_ nets: [Net]) -> [Net] {
    var best: [String: Net] = [:]
    for n in nets where !n.ssid.isEmpty { if (best[n.ssid]?.rssi ?? .min) < n.rssi { best[n.ssid] = n } }
    return Array(best.values)
}

/// Signal bars for the wifi symbol's variable value (0...1), like the system menu.
func bars(_ rssi: Int) -> Double { rssi >= -60 ? 1 : rssi >= -70 ? 0.67 : rssi >= -80 ? 0.34 : 0 }

/// Known = saved networks in range (connected first, then saved order); other = the rest by name.
func split(nets: [Net], saved: [String], current: String?) -> (known: [Net], other: [Net]) {
    let rank = Dictionary(saved.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
    let known = nets.filter { rank[$0.ssid] != nil || $0.ssid == current }
        .sorted { ($0.ssid == current ? -1 : rank[$0.ssid] ?? .max) < ($1.ssid == current ? -1 : rank[$1.ssid] ?? .max) }
    let other = nets.filter { rank[$0.ssid] == nil && $0.ssid != current }
        .sorted { $0.ssid.localizedCaseInsensitiveCompare($1.ssid) == .orderedAscending }
    return (known, other)
}

class WiFi: NSObject, CLLocationManagerDelegate, CWEventDelegate {
    let iface = CWWiFiClient.shared().interface()
    let location = CLLocationManager()
    var nets: [Net] = []
    var saved: [String] = []
    /// The menu's switch only flips this; real macOS Wi-Fi is never turned off from here (Fn+Command does that).
    /// Starts off: the item looks like Wi-Fi turned off until its switch is flipped.
    var fakeOff = true
    var power: Bool { !fakeOff && (iface?.powerOn() ?? false) }
    var current: String? { iface?.ssid() }
    /// Joined to a network. RSSI is 0 when not; unlike ssid() it needs no Location permission.
    var associated: Bool { (iface?.rssiValue() ?? 0) != 0 }
    @available(macOS 26, *) var iconState: WiFiIcon.State { !power ? .off : associated ? .connected : .searching }
    var onChange: (() -> Void)? // called on main whenever Wi-Fi turns on/off or joins/leaves a network, from anywhere

    override init() {
        super.init()
        location.delegate = self
        CWWiFiClient.shared().delegate = self
        try? CWWiFiClient.shared().startMonitoringEvent(with: .powerDidChange)
        try? CWWiFiClient.shared().startMonitoringEvent(with: .linkDidChange)
    }

    func askLocation() {
        if location.authorizationStatus == .notDetermined { location.requestWhenInUseAuthorization() }
    }

    func powerStateDidChangeForWiFiInterface(withName interfaceName: String) { DispatchQueue.main.async { self.onChange?() } }
    func linkDidChangeForWiFiInterface(withName interfaceName: String) { DispatchQueue.main.async { self.onChange?() } }

    /// Scans off the main thread (takes ~1-3 s), then calls back on main.
    func scan(_ done: @escaping () -> Void) {
        DispatchQueue.global().async { [self] in
            let found = (try? iface?.scanForNetworks(withSSID: nil)) ?? []
            let nets = dedupe(found.map { Net(ssid: $0.ssid ?? "", rssi: $0.rssiValue, secure: !$0.supportsSecurity(.none)) })
            let saved = (iface?.configuration()?.networkProfiles.array as? [CWNetworkProfile] ?? []).compactMap(\.ssid)
            DispatchQueue.main.async { self.nets = nets; self.saved = saved; done() }
        }
    }

    // ponytail: look only, the real radio stays as it is. Resets to off at launch.
    func setPower(_ on: Bool) {
        fakeOff = !on
        onChange?()
    }

    /// Joins a saved or open network; networksetup takes saved passwords from the system keychain.
    func join(_ ssid: String) {
        WiFiSwitch.cancelRejoin() // picked here: stop Fn+Command's rejoin of another network
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
        p.arguments = ["-setairportnetwork", iface?.interfaceName ?? "en0", ssid]
        try? p.run()
    }

    /// Personal Hotspot row. ponytail: macOS gives apps no iPhone signal/battery, so these are fixed values;
    /// the name is the first saved network that looks like an iPhone hotspot. nil hides the section.
    var hotspot: (name: String, bars: Double, tech: String, charge: CGFloat)? {
        saved.first { $0.contains("iPhone") }.map { ($0, 1, "4G", 0.74) }
    }
}

// MARK: - Fn+Command switch

/// Real Wi-Fi on/off (Fn+Command). "Off" remembers the network it was on; "on" rejoins that one right away, then
/// again every 5 s for up to 30 s until connected to it: macOS auto-join alone is slow and may pick another saved
/// network. Without Location permission (or not connected) there's nothing to remember and auto-join picks, as before.
/// Blocking: call toggle() off the main thread, one at a time. The rejoin runs on its own thread.
final class WiFiSwitch {
    private static let lock = NSLock()
    private static var before: String?        // network at the last "off"
    private static var running: WiFiSwitch?   // the rejoin in progress
    private let ssid: String
    private var stopped = false
    private var proc: Process?

    private init(_ ssid: String) { self.ssid = ssid }

    /// The new power state; nil = no Wi-Fi on this Mac.
    static func toggle(timeout: Double = 30, every: Double = 5) throws -> Bool? {
        guard let i = CWWiFiClient.shared().interface() else { return nil }
        let on = !i.powerOn()
        let was = cancelRejoin() // any switch stops a rejoin still running
        if !on { lock.lock(); before = i.ssid() ?? was; lock.unlock() } // off mid-rejoin: still that network
        try i.setPower(on)
        lock.lock(); let target = on ? before : nil; lock.unlock()
        if let target {
            let r = WiFiSwitch(target)
            lock.lock(); running = r; lock.unlock()
            Thread.detachNewThread { r.rejoin(i, timeout, every) }
        }
        return on
    }

    /// Stops the rejoin in progress, if any (its networksetup too). Returns the network it was after.
    @discardableResult static func cancelRejoin() -> String? {
        lock.lock(); defer { lock.unlock() }
        guard let r = running else { return nil }
        running = nil
        r.stopped = true
        r.proc?.terminate()
        return r.ssid
    }

    private var live: Bool { WiFiSwitch.lock.lock(); defer { WiFiSwitch.lock.unlock() }; return !stopped }

    private func rejoin(_ i: CWInterface, _ timeout: Double, _ every: Double) {
        let connected = { i.rssiValue() != 0 && i.ssid() == self.ssid }
        var n = 0
        while !i.powerOn(), n < 15 { Thread.sleep(forTimeInterval: 0.2); n += 1 } // radio on: max 3 s
        let end = Date().addingTimeInterval(timeout)
        while live, Date() < end, !connected() {
            join(i.interfaceName ?? "en0")
            let next = min(Date().addingTimeInterval(every), end)
            while live, Date() < next, !connected() { Thread.sleep(forTimeInterval: 0.25) }
        }
        // Done, connected or not: after 30 s macOS auto-join keeps trying by itself.
        WiFiSwitch.lock.lock()
        if WiFiSwitch.running === self { WiFiSwitch.running = nil }
        WiFiSwitch.lock.unlock()
    }

    /// networksetup, waited for, so two joins never overlap. Output dropped: it can contain the network name.
    private func join(_ name: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
        p.arguments = ["-setairportnetwork", name, ssid]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        WiFiSwitch.lock.lock()
        let ok = !stopped && (try? p.run()) != nil
        if ok { proc = p }
        WiFiSwitch.lock.unlock()
        guard ok else { return }
        p.waitUntilExit()
        WiFiSwitch.lock.lock(); proc = nil; WiFiSwitch.lock.unlock()
    }
}

// MARK: - Menu bar icon

/// The status item's Wi-Fi icon, animated between off / searching / connected like the system one.
/// The system icon is SwiftUI inside Control Center; these steps were matched frame by frame against a screen recording
/// of it on macOS 27 (.reanimate/wifi-toggle):
///  off:        arcs Draw Off, then "wifi.slash" scales up with its slash drawing on
///  searching:  "wifi.slash" scales down, then a dim "wifi" draws on and pulses (variable color, iterative)
///  connected:  dim icon draws off and on again, then brightens
/// ponytail: always full bars, never the real signal strength.
@available(macOS 26, *) // Draw On/Off symbol effects
final class WiFiIcon {
    enum State { case off, searching, connected }

    private final class PassView: NSImageView { override func hitTest(_ p: NSPoint) -> NSView? { nil } }
    // Size, weight and offset found by diffing menu bar screenshots against the system icon (2x display):
    // the default symbol size draws ~10% smaller and 1 pt lower than the real one.
    private static let cfg = NSImage.SymbolConfiguration(pointSize: 14.875, weight: .medium)
    private static func symbol(_ name: String, _ cfg: NSImage.SymbolConfiguration = cfg) -> NSImage {
        let i = NSImage(systemSymbolName: name, accessibilityDescription: nil)!.withSymbolConfiguration(cfg)!
        i.isTemplate = true
        return i
    }
    private let wifi = symbol("wifi"), slash = symbol("wifi.slash")
    /// Stand-in for "nothing" as the start of the slash's scale-up: a replace needs a symbol on both ends, and a 1 pt one
    /// is a 2x1 pt speck. Only as a start: replacing *to* it lays the outgoing icon out at its tiny frame (jumps aside).
    private let none = symbol("wifi", .init(pointSize: 1, weight: .medium))
    private let searching = VariableColorSymbolEffect.variableColor.iterative.dimInactiveLayers.nonReversing
    /// Two persistent views; "w" is hidden only by Draw Off, "s" only by Disappear. Swapping images under a running
    /// effect flashes the old one, so neither view ever swaps while visible.
    private let w = PassView(), s = PassView()
    private let button: NSStatusBarButton
    private var shown: State, target: State, busy = false

    init(button: NSStatusBarButton, state: State) {
        self.button = button
        shown = state; target = state
        let bw = button.bounds.width, bh = button.bounds.height
        let up = (bh - 21) / 2 + 4 // symbol origin, measured from the bottom of a 22x21 pt canvas centered in the button
        for v in [w, s] {
            v.imageScaling = .scaleNone
            // +0.25 pt: an image view lands its symbol differently than a drawn button image; swept against the system icon
            v.frame = NSRect(x: (bw - 22) / 2 + 1.3125, y: button.isFlipped ? bh - up - wifi.size.height : up,
                             width: wifi.size.width, height: wifi.size.height)
            button.addSubview(v)
        }
        w.image = wifi
        s.image = slash
        if state != .off { s.addSymbolEffect(.disappear, options: .nonRepeating, animated: false) }
        switch state {
        case .off: w.addSymbolEffect(.drawOff, options: .nonRepeating, animated: false)
        case .searching: w.addSymbolEffect(searching)
        case .connected: break
        }
        label()
    }

    func set(_ new: State) { target = new; step() }

    /// One transition at a time; off -> connected goes through searching, like the system.
    private func step() {
        guard !busy, shown != target else { return }
        let from = shown, to: State = shown == .off ? .searching : target
        shown = to
        busy = true
        after(animate(from, to)) { self.busy = false; self.step() }
        label()
    }

    /// Starts the animation and returns how long it runs.
    private func animate(_ from: State, _ to: State) -> Double {
        switch (from, to) {
        case (_, .off):
            w.removeAllSymbolEffects(animated: false)
            w.alphaValue = 1
            w.addSymbolEffect(.drawOff, options: .speed(1.25)) // the system's runs faster than the default
            after(0.1) { // the incoming scale-up starts near zero, so it overlaps the end of Draw Off
                self.s.image = self.none
                self.s.removeAllSymbolEffects(animated: false) // ends Disappear; `none` is all there is to show
                DispatchQueue.main.async { self.s.setSymbolImage(self.slash, contentTransition: .replace.downUp.byLayer) }
            }
            return 0.6
        case (.off, _):
            s.addSymbolEffect(.disappear.down.byLayer)
            after(0.36) {
                self.w.image = WiFiIcon.symbol("wifi") // a new image starts drawn off; the old one would flash before drawing on
                self.w.addSymbolEffect(self.searching)
                self.w.addSymbolEffect(.drawOn)
            }
            return 0.75
        case (_, .connected):
            w.removeAllSymbolEffects(animated: false)
            w.alphaValue = 0.3 // the system's dim level, measured
            w.addSymbolEffect(.drawOff)
            after(0.3) { self.w.addSymbolEffect(.drawOn) }
            after(0.65) { NSAnimationContext.runAnimationGroup { c in c.duration = 0.3; self.w.animator().alphaValue = 1 } }
            return 0.95
        default: // connected -> searching
            w.addSymbolEffect(searching)
            return 0
        }
    }

    private func label() { button.setAccessibilityLabel(shown == .off ? "Wi-Fi, off" : "Wi-Fi") }
    private func after(_ t: Double, _ f: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
}

// MARK: - Layout (points, measured from the system menu on macOS 27)

enum L {
    static let width: CGFloat = 308
    static let inset: CGFloat = 14       // left edge of circles, text of headers
    static let circle: CGFloat = 26
    static let textX: CGFloat = 48.5     // network names
    static let rowH: CGFloat = 32
    static let headerH: CGFloat = 32
    static let trailing: CGFloat = 14    // right edge of switch / accessories
    static let sectionH: CGFloat = 22
    static let settingsH: CGFloat = 24
    static let otherH: CGFloat = 22
    static let dx: CGFloat = 5           // menu right edge past the status button's right edge
    static let dy: CGFloat = 8.5         // gap under the menu bar
    static let blue = NSColor.controlAccentColor // measured against the system switch: within 5/255
    static let circleBlue = NSColor.systemBlue // measured: exact
    // Grays as white at fixed opacity, tuned until screenshots of this menu matched the system one,
    // so they blend like it over any background (the menu lightens what custom views draw).
    static let primary = NSColor.white.withAlphaComponent(0.893)   // titles
    static let secondary = NSColor.white.withAlphaComponent(0.297) // section headers, "Other Networks"
    static let chevron = NSColor.white.withAlphaComponent(0.385)
    static let accessory = NSColor.white.withAlphaComponent(0.378) // lock, bars, "4G"
    static let circleGray = NSColor.white.withAlphaComponent(0.09)
    static let hotspotGlyph = NSColor.white.withAlphaComponent(0.418)
    static let batteryLit = NSColor.white.withAlphaComponent(0.238)
    static let batteryUnlit = NSColor.white.withAlphaComponent(0.113)
}

func symbol(_ name: String, size: CGFloat, weight: NSFont.Weight = .regular, value: Double? = nil) -> NSImage? {
    let img = value == nil ? NSImage(systemSymbolName: name, accessibilityDescription: nil)
        : NSImage(systemSymbolName: name, variableValue: value!, accessibilityDescription: nil)
    return img?.withSymbolConfiguration(.init(pointSize: size, weight: weight))
}

/// Draws a template symbol tinted with a color, centered at a point (flipped coordinates).
/// Tints with the opaque color and applies its alpha when compositing, so translucent grays stay translucent.
func drawSymbol(_ img: NSImage?, color: NSColor, center: NSPoint) {
    guard let img else { return }
    let tinted = NSImage(size: img.size, flipped: false) { r in
        img.draw(in: r); color.withAlphaComponent(1).set(); r.fill(using: .sourceAtop); return true }
    tinted.draw(in: NSRect(x: center.x - img.size.width / 2, y: center.y - img.size.height / 2,
                           width: img.size.width, height: img.size.height),
                from: .zero, operation: .sourceOver, fraction: color.alphaComponent, respectFlipped: true, hints: nil)
}

/// One clickable row: optional circle icon, title, right-side accessory. Highlights like a menu item.
final class RowView: NSView {
    var title = ""
    var titleFont = NSFont.menuFont(ofSize: 13)
    var titleColor = L.primary
    var titleDY: CGFloat = 0
    var titleX = L.textX
    var circleColor: NSColor?
    var circleSymbol: NSImage?
    var circleSymbolColor = NSColor.white
    var accessory: ((NSRect) -> Void)?
    var onClick: (() -> Void)?
    var closesMenu = true
    var highlights = true

    override var isFlipped: Bool { true }

    init(height: CGFloat = L.rowH) { super.init(frame: NSRect(x: 0, y: 0, width: L.width, height: height)) }
    required init?(coder: NSCoder) { nil }

    override func draw(_ r: NSRect) {
        if highlights, enclosingMenuItem?.isHighlighted == true {
            NSColor.labelColor.withAlphaComponent(0.1).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 0), xRadius: 8, yRadius: 8).fill()
        }
        let midY = bounds.midY
        if let c = circleColor {
            c.setFill()
            NSBezierPath(ovalIn: NSRect(x: L.inset, y: midY - L.circle / 2, width: L.circle, height: L.circle)).fill()
            drawSymbol(circleSymbol, color: circleSymbolColor, center: NSPoint(x: L.inset + L.circle / 2, y: midY))
        }
        let s = NSAttributedString(string: title, attributes: [.font: titleFont, .foregroundColor: titleColor])
        s.draw(at: NSPoint(x: titleX, y: midY - s.size().height / 2 + titleDY))
        accessory?(bounds)
    }

    override func mouseUp(with e: NSEvent) {
        onClick?()
        if closesMenu { enclosingMenuItem?.menu?.cancelTracking() }
    }
}

// MARK: - Connect HUD (screenshot 1)

/// Draws the connect pill's contents: white circle + blue wifi glyph, "Wi-Fi" title, SSID subtitle.
/// Points measured from a 2x capture (.reanimate ref images/1.png): circle dia 36 at x 13; text at x 56,
/// baselines 28 / 44 pt from the top; subtitle font 11, title 13 bold.
final class PillView: NSView {
    var ssid = "Wi-Fi" { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }
    override func draw(_ r: NSRect) {
        let dia: CGFloat = 36, cx: CGFloat = 13 + dia / 2, cy = bounds.height / 2
        NSColor.white.setFill()
        NSBezierPath(ovalIn: NSRect(x: 13, y: cy - dia / 2, width: dia, height: dia)).fill()
        drawSymbol(symbol("wifi", size: 15, weight: .semibold), color: .systemBlue, center: NSPoint(x: cx, y: cy))
        let tf = NSFont.systemFont(ofSize: 13, weight: .bold), sf = NSFont.systemFont(ofSize: 11, weight: .regular)
        NSAttributedString(string: "Wi-Fi", attributes: [.font: tf, .foregroundColor: L.primary])
            .draw(at: NSPoint(x: 56, y: 28 - tf.ascender))
        NSAttributedString(string: ssid, attributes: [.font: sf, .foregroundColor: NSColor.white.withAlphaComponent(0.62)])
            .draw(at: NSPoint(x: 56, y: 44 - sf.ascender))
    }
}

/// The dark pill macOS flashes under the menu bar on Wi-Fi connect. Slides down + fades in, holds, slides up + out.
final class ConnectHUD {
    static let size = NSSize(width: 138, height: 63)
    private let panel = NSPanel(contentRect: NSRect(origin: .zero, size: ConnectHUD.size),
                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    private let pill = PillView(frame: NSRect(origin: .zero, size: ConnectHUD.size))
    private var dismiss: DispatchWorkItem?

    init() {
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let fx = NSVisualEffectView(frame: panel.contentView!.bounds)
        fx.autoresizingMask = [.width, .height]
        fx.material = .hudWindow
        fx.blendingMode = .behindWindow
        fx.state = .active
        fx.maskImage = ConnectHUD.capsule(ConnectHUD.size)
        fx.addSubview(pill)
        panel.contentView!.addSubview(fx)
    }

    /// Capsule window mask (radius = height/2), resizable so the blur and shadow take the pill's shape.
    static func capsule(_ s: NSSize) -> NSImage {
        let r = s.height / 2
        let img = NSImage(size: s, flipped: false) { rect in
            NSColor.black.setFill(); NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill(); return true }
        img.capInsets = NSEdgeInsets(top: r, left: r, bottom: r, right: r)
        img.resizingMode = .stretch
        return img
    }

    /// Shows the pill centered under `button` (just below the menu bar), or top-center of the main screen if nil.
    func show(ssid: String, under button: NSStatusBarButton?) {
        pill.ssid = ssid
        let W = ConnectHUD.size.width, H = ConnectHUD.size.height
        let screen = button?.window?.screen ?? NSScreen.main
        let area = screen?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let (midX, barBottom): (CGFloat, CGFloat)
        if let b = button, let win = b.window {
            let r = win.convertToScreen(b.convert(b.bounds, to: nil))
            midX = r.midX; barBottom = r.minY
        } else {
            midX = area.midX; barBottom = area.maxY - 24
        }
        let x = min(max(midX - W / 2, area.minX + 4), area.maxX - W - 4)
        let y = barBottom - 6 - H // 6 pt gap under the menu bar
        panel.alphaValue = 0
        panel.setFrame(NSRect(x: x, y: y + 8, width: W, height: H), display: false) // starts 8 pt higher
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { c in
            c.duration = 0.3
            panel.animator().setFrame(NSRect(x: x, y: y, width: W, height: H), display: true)
            panel.animator().alphaValue = 1
        }
        dismiss?.cancel()
        let d = DispatchWorkItem { [weak self] in self?.hide(x: x, y: y) }
        dismiss = d
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: d)
    }

    private func hide(x: CGFloat, y: CGFloat) {
        NSAnimationContext.runAnimationGroup({ c in
            c.duration = 0.3
            panel.animator().setFrame(NSRect(x: x, y: y + 8, width: ConnectHUD.size.width, height: ConnectHUD.size.height), display: true)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in self?.panel.orderOut(nil) })
    }
}

// MARK: - Menu

final class WiFiMenu: NSObject, NSMenuDelegate {
    let wifi: WiFi
    let menu = NSMenu()
    let hud = ConnectHUD()
    weak var anchor: NSStatusBarButton? // the fake Wi-Fi status button, for anchoring the connect HUD
    var expanded = false

    init(wifi: WiFi = WiFi()) {
        self.wifi = wifi
        super.init()
        menu.delegate = self
        wifi.scan {}
    }

    /// Status item action: pops the menu right-aligned under the button, where the system puts its Wi-Fi menu.
    @objc func open(_ button: NSStatusBarButton) {
        anchor = button
        wifi.askLocation()
        expanded = false
        rebuild()
        wifi.scan { [weak self] in self?.rebuild() } // fresh results fill in while the menu is open
        button.highlight(true)
        let r = button.window!.convertToScreen(button.convert(button.bounds, to: nil))
        menu.popUp(positioning: nil, at: NSPoint(x: r.maxX + L.dx - menu.size.width, y: r.minY - L.dy), in: nil)
        button.highlight(false)
    }

    func rebuild() {
        menu.removeAllItems()
        menu.addItem(view(header()))
        guard wifi.power else { return settings() }
        if let h = wifi.hotspot {
            menu.addItem(.separator())
            menu.addItem(view(sectionRow("Personal Hotspot")))
            menu.addItem(view(hotspotRow(h)))
        }
        let (known, other) = split(nets: wifi.nets, saved: wifi.saved, current: wifi.current)
        if !known.isEmpty {
            menu.addItem(.separator())
            menu.addItem(view(sectionRow("Known Networks")))
            for n in known { menu.addItem(view(netRow(n))) }
        }
        menu.addItem(.separator())
        menu.addItem(view(otherRow()))
        if expanded { for n in other { menu.addItem(view(netRow(n))) } }
        settings()
    }

    func settings() {
        menu.addItem(.separator())
        let v = RowView(height: L.settingsH)
        v.title = "Wi-Fi Settings…"
        v.titleX = L.inset
        v.titleDY = -1
        v.onClick = { [weak self] in self?.openSettings() }
        menu.addItem(view(v))
    }

    func sectionRow(_ title: String) -> NSView {
        let v = RowView(height: L.sectionH)
        v.title = title
        v.titleFont = .systemFont(ofSize: 12, weight: .semibold)
        v.titleColor = L.secondary
        v.titleX = L.inset
        v.highlights = false
        v.closesMenu = false
        return v
    }

    func view(_ v: NSView) -> NSMenuItem {
        let item = NSMenuItem()
        item.view = v
        return item
    }

    func header() -> NSView {
        let v = RowView(height: L.headerH)
        v.title = "Wi-Fi"
        v.titleFont = .systemFont(ofSize: 13, weight: .bold)
        v.titleX = L.inset
        v.highlights = false
        v.closesMenu = false
        let on = wifi.power
        v.accessory = { b in
            let sw = NSRect(x: b.maxX - L.trailing - 54, y: b.midY - 12, width: 54, height: 24)
            (on ? L.blue : NSColor.labelColor.withAlphaComponent(0.15)).setFill()
            NSBezierPath(roundedRect: sw, xRadius: 12, yRadius: 12).fill()
            NSColor.white.setFill()
            NSBezierPath(roundedRect: NSRect(x: on ? sw.maxX - 34 : sw.minX + 2, y: sw.minY + 2, width: 32, height: 20),
                         xRadius: 10, yRadius: 10).fill()
        }
        v.onClick = { [weak self] in self?.togglePower(!on) }
        return v
    }

    func hotspotRow(_ h: (name: String, bars: Double, tech: String, charge: CGFloat)) -> NSView {
        let v = RowView()
        v.title = h.name
        v.circleColor = L.circleGray
        v.circleSymbol = symbol("personalhotspot", size: 13)
        v.circleSymbolColor = L.hotspotGlyph
        v.accessory = { b in
            drawSymbol(symbol("cellularbars", size: 13.2, value: h.bars), color: L.accessory, center: NSPoint(x: 238.25, y: b.midY + 0.5))
            let t = NSAttributedString(string: h.tech, attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: L.accessory])
            t.draw(at: NSPoint(x: 252.5, y: b.midY - t.size().height / 2 - 0.5))
            // Battery: solid pill, lit part = charge, darker rest, small nub (no SF Symbol draws it this way)
            let body = NSRect(x: 272, y: b.midY - 5.5, width: 19, height: 10)
            let pill = NSBezierPath(roundedRect: body, xRadius: 3, yRadius: 3)
            L.batteryUnlit.setFill(); pill.fill()
            NSGraphicsContext.saveGraphicsState(); pill.addClip()
            L.batteryLit.setFill(); NSRect(x: body.minX, y: body.minY, width: body.width * h.charge, height: body.height).fill()
            NSGraphicsContext.restoreGraphicsState()
            L.batteryUnlit.setFill()
            NSBezierPath(roundedRect: NSRect(x: body.maxX + 0.5, y: b.midY - 2.5, width: 1.5, height: 4), xRadius: 0.75, yRadius: 0.75).fill()
        }
        v.onClick = { [weak self] in self?.wifi.join(h.name) }
        return v
    }

    func netRow(_ n: Net) -> NSView {
        let v = RowView()
        let on = n.ssid == wifi.current
        v.title = n.ssid
        v.circleColor = on ? L.circleBlue : L.circleGray
        v.circleSymbol = symbol("wifi", size: 13, weight: .semibold, value: bars(n.rssi))
                if n.secure {
            v.accessory = { b in
                drawSymbol(symbol("lock.fill", size: 13), color: L.accessory, center: NSPoint(x: 287.5, y: b.midY + 0.5))
            }
        }
        let saved = wifi.saved.contains(n.ssid)
        v.onClick = { [weak self] in
            guard let self, !on else { return }
            // ponytail: no password prompt of our own; new secured networks go to System Settings
            if saved || !n.secure {
                self.wifi.join(n.ssid)
                self.hud.show(ssid: n.ssid, under: self.anchor) // the connect pill, like the system (screenshot 1)
            } else { self.openSettings() }
        }
        return v
    }

    func otherRow() -> NSView {
        let v = RowView(height: L.otherH)
        v.title = "Other Networks"
        v.titleFont = .systemFont(ofSize: 12, weight: .semibold)
        v.titleColor = L.secondary
        v.titleX = L.inset
        v.closesMenu = false
        v.accessory = { [expanded] b in
            drawSymbol(symbol(expanded ? "chevron.down" : "chevron.right", size: 12, weight: .semibold),
                       color: L.chevron, center: NSPoint(x: b.maxX - L.trailing - 5, y: b.midY))
        }
        v.onClick = { [weak self] in self?.expanded.toggle(); self?.rebuild() }
        return v
    }

    func togglePower(_ on: Bool) {
        wifi.setPower(on)
        rebuild()
    }

    @objc func openSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.wifi-settings-extension")!)
    }
}
