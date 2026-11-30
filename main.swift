// DisplayToggle: status-bar popover that shows every display in its real
// arrangement, with a switch inside each tile to disconnect / reconnect it.
// Uses the private CoreGraphics call CGSConfigureDisplayEnabled (same
// mechanism as Lunar / BetterDisplay "disconnect"). Private API: may break
// with an OS update.
import Cocoa
import SwiftUI

// MARK: - Private API

typealias ConfigureDisplayEnabled = @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Bool) -> CGError
let configureDisplayEnabled: ConfigureDisplayEnabled? = {
    guard let p = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSConfigureDisplayEnabled") else { return nil }
    return unsafeBitCast(p, to: ConfigureDisplayEnabled.self)
}()

func activeDisplays() -> [CGDirectDisplayID] {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0
    CGGetActiveDisplayList(16, &ids, &n)
    // With nothing left to show on, macOS adds a placeholder display (a new ID each time, vendor 'unkn',
    // model 'virt') that nobody can see. Seen on macOS 27.2. Not a real display, so it never counts.
    return ids.prefix(Int(n)).filter { CGDisplayVendorNumber($0) != 0x756E6B6E || CGDisplayModelNumber($0) != 0x76697274 }
}

struct Change: Equatable {
    let id: CGDirectDisplayID
    let enable: Bool
}

/// The changes that leave exactly `target` on, given `on`. Nil when `target` is empty: that would be a black screen.
func plan(from on: Set<CGDirectDisplayID>, to target: Set<CGDirectDisplayID>) -> [Change]? {
    guard !target.isEmpty else { return nil }
    // Enables first, so the transaction never asks for a moment with nothing on.
    return target.subtracting(on).sorted().map { Change(id: $0, enable: true) }
         + on.subtracting(target).sorted().map { Change(id: $0, enable: false) }
}

/// Takes the displays from `on` to exactly `target` in one transaction: one reconfiguration, all or nothing.
func setDisplays(from on: Set<CGDirectDisplayID>, to target: Set<CGDirectDisplayID>) -> String? {
    guard let fn = configureDisplayEnabled else { return "CGSConfigureDisplayEnabled not available on this macOS" }
    guard let changes = plan(from: on, to: target) else { return "Refusing: that would turn off every display" }
    if changes.isEmpty { return nil }
    var cfg: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&cfg) == .success else { return "CGBeginDisplayConfiguration failed" }
    for c in changes {
        let err = fn(cfg, c.id, c.enable)
        guard err == .success else { CGCancelDisplayConfiguration(cfg); return "CGSConfigureDisplayEnabled: \(err.rawValue)" }
    }
    // .forSession: a re-login or reboot always brings displays back.
    let done = CGCompleteDisplayConfiguration(cfg, .forSession)
    return done == .success ? nil : "CGCompleteDisplayConfiguration: \(done.rawValue)"
}

// MARK: - Model

struct Display: Identifiable, Codable, Equatable {
    let id: CGDirectDisplayID
    var name: String
    var bounds: CGRect
    var builtin: Bool
    var isMain: Bool
    var isOn: Bool
    var offByApp: Bool   // we disabled it, so keep showing it as a tile
}

/// What the one-click switch does now. Derived from the real displays, so a stale saved layout
/// (after sleep/wake brought everything back, or a tile flipped by hand) never shows the wrong button.
enum QuickSwitch: Equatable { case builtinOnly, restore, none }

func nextQuickSwitch(_ displays: [Display], saved: Set<CGDirectDisplayID>?) -> QuickSwitch {
    guard let panel = displays.first(where: \.builtin) else { return .none }
    if displays.contains(where: { !$0.builtin && $0.isOn }) { return .builtinOnly }
    return panel.isOn && saved != nil ? .restore : .none
}

@MainActor final class Model: ObservableObject {
    @Published var displays: [Display] = []
    @Published var error: String?
    /// The displays that were on before Built-in Only; Restore Layout turns exactly these back on.
    /// Persisted so Restore still works after the app is relaunched.
    @Published private(set) var saved: Set<CGDirectDisplayID>? {
        didSet { UserDefaults.standard.set(saved.map { $0.map(Int.init) }, forKey: savedKey) }
    }
    private let key = "knownDisplays"
    private let savedKey = "savedLayout"
    // Last known state of every display we have seen, persisted so a disabled
    // display still has a tile (and a switch to come back) after relaunch.
    private var known: [CGDirectDisplayID: Display] = [:]
    // We forced the panel on because nothing else was left; turn it off again when an external returns.
    // ponytail: in memory only, so quitting while undocked just leaves the panel on.
    private var restoreBuiltinOff = false
    // CGCompleteDisplayConfiguration delivers screen-change notifications before it returns, while the
    // display list is half switched (seen on macOS 27.2: briefly empty, or still listing displays going off).
    // refresh() must not act on that: it would forget the externals going off, or start a nested switch.
    private var switching = false
    // Externals coming back retrain their links for seconds after the switch returns, and the list can be
    // empty for a moment (seen 1.3 s after a Restore). Rescuing then flashes the panel on and off again.
    // ponytail: fixed 8 s grace, from one machine with two DisplayPort externals; a real black screen
    // still gets the panel back, 8 s later than otherwise.
    private var settledAt = Date.distantPast

    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let list = try? JSONDecoder().decode([Display].self, from: data) {
            known = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
        }
        if let ids = UserDefaults.standard.array(forKey: savedKey) as? [Int] {
            saved = Set(ids.map { CGDirectDisplayID($0) })
        }
        refresh()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        // A black screen has no other way out, so don't rely on the notification firing with zero
        // displays. This also retries a failed switch; otherwise it only reads the display list.
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                let active = activeDisplays()
                let externalBack = active.contains { CGDisplayIsBuiltin($0) == 0 }
                guard let self, active.isEmpty || (self.restoreBuiltinOff && externalBack) else { return }
                self.refresh()
            }
        }
    }

    func refresh() {
        guard !switching else { return }  // write() refreshes when the switch is done
        let active = activeDisplays()
        for id in active {
            known[id] = Display(id: id, name: name(of: id), bounds: CGDisplayBounds(id),
                                builtin: CGDisplayIsBuiltin(id) != 0, isMain: CGDisplayIsMain(id) != 0,
                                isOn: true, offByApp: false)
        }
        for (id, d) in known where !active.contains(id) {
            if d.builtin || d.offByApp { known[id]!.isOn = false; known[id]!.isMain = false }
            else { known[id] = nil }  // unplugged external: forget it
        }
        if !known.values.contains(where: \.builtin) {
            // Never seen the panel on (already off at first launch): seed a tile so it can be turned on.
            // ponytail: placed under the main display at a typical 14" size; real bounds replace it once seen.
            let main = known.values.first(where: \.isMain)?.bounds ?? CGRect(x: 0, y: 0, width: 1800, height: 1169)
            let id = CGDirectDisplayID(max(UserDefaults.standard.integer(forKey: "builtinDisplayID"), 1))
            known[id] = Display(id: id, name: "Built-in Display",
                                bounds: CGRect(x: main.minX, y: main.maxY, width: 1800, height: 1169),
                                builtin: true, isMain: false, isOn: false, offByApp: false)
        }
        displays = known.values.sorted { $0.id < $1.id }
        if let data = try? JSONEncoder().encode(displays) { UserDefaults.standard.set(data, forKey: key) }

        guard let panel = known.values.first(where: \.builtin)?.id else { return }
        if active.isEmpty {
            guard Date() >= settledAt else { return }  // still settling; the 2 s timer checks again
            error = write(from: [], to: [panel])
            if error == nil { restoreBuiltinOff = true }
        } else if restoreBuiltinOff, active.contains(panel), active.contains(where: { $0 != panel }) {
            error = write(from: Set(active), to: Set(active).subtracting([panel]))
            if error == nil {
                restoreBuiltinOff = false
                known[panel]?.offByApp = true
                refresh()
            }
        }
    }

    /// The only place the model changes displays. Holds refresh() off until the switch is done,
    /// then refreshes once with the settled list.
    private func write(from on: Set<CGDirectDisplayID>, to target: Set<CGDirectDisplayID>) -> String? {
        switching = true
        defer { switching = false }
        let err = setDisplays(from: on, to: target)
        settledAt = Date().addingTimeInterval(8)
        // ponytail: screen-change notification usually fires; the delayed refresh covers when it doesn't.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.refresh() }
        return err
    }

    func toggle(_ d: Display) {
        let on = Set(activeDisplays())
        _ = switchTo(d.isOn ? on.subtracting([d.id]) : on.union([d.id]), from: on)
    }

    /// Built-in only, or back to the layout saved when Built-in Only was used.
    /// Returns true when it switched (the caller may close the popover; its display can be gone).
    @discardableResult func quickSwitch() -> Bool {
        let on = Set(activeDisplays())
        switch quickSwitchAction {
        case .builtinOnly:
            guard let panel = known.values.first(where: \.builtin)?.id, switchTo([panel], from: on) else { return false }
            saved = on
            return true
        case .restore:
            return saved.map { switchTo($0, from: on) } ?? false
        case .none:
            return false
        }
    }

    var quickSwitchAction: QuickSwitch { nextQuickSwitch(displays, saved: saved) }

    /// Every switch the user asks for goes through here.
    private func switchTo(_ target: Set<CGDirectDisplayID>, from on: Set<CGDirectDisplayID>) -> Bool {
        error = write(from: on, to: target)
        guard error == nil else { return false }
        restoreBuiltinOff = false  // the user decided; don't override it later
        // Mark before refresh() runs, or it forgets an external that is off.
        for id in on.subtracting(target) { known[id]?.offByApp = true }
        refresh()
        return true
    }

    var builtinOn: Bool { displays.first(where: \.builtin)?.isOn ?? false }

    private func name(of id: CGDirectDisplayID) -> String {
        NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == id }?
            .localizedName ?? (CGDisplayIsBuiltin(id) != 0 ? "Built-in Display" : "Display \(id)")
    }
}

// MARK: - Views

struct DisplayTile: View {
    let d: Display
    let onToggle: () -> Void
    @State private var hover = false

    var body: some View {
        ZStack(alignment: .top) {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(d.isOn
                      ? LinearGradient(colors: [Color.accentColor.opacity(0.85), Color.accentColor.opacity(0.55)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                      : LinearGradient(colors: [Color.primary.opacity(0.12), Color.primary.opacity(0.06)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing))
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(d.isOn ? Color.white.opacity(0.35) : Color.primary.opacity(0.25),
                              style: StrokeStyle(lineWidth: 1, dash: d.isOn ? [] : [4, 3]))
            if d.isMain {  // menu-bar strip marks the main display
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.white.opacity(0.3)).frame(height: 7).padding(1)
                    .mask(Rectangle().frame(height: 6).frame(maxHeight: .infinity, alignment: .top))
            }
            VStack(spacing: 4) {
                Spacer(minLength: 0)
                Image(systemName: d.builtin ? "laptopcomputer" : "display")
                    .font(.system(size: 18, weight: .light))
                Text(d.name).font(.system(size: 11, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.7)
                Text(verbatim: "\(Int(d.bounds.width)) × \(Int(d.bounds.height))")
                    .font(.system(size: 9, design: .monospaced)).opacity(0.75)
                Spacer(minLength: 0)
                Toggle("", isOn: Binding(get: { d.isOn }, set: { _ in onToggle() }))
                    .toggleStyle(.switch).controlSize(.mini).labelsHidden()
                    .tint(.green)
                    .padding(.bottom, 6)
            }
            .foregroundStyle(d.isOn ? Color.white : Color.primary.opacity(0.7))
            .padding(.horizontal, 6)
        }
        .scaleEffect(hover ? 1.03 : 1)
        .shadow(color: .black.opacity(hover ? 0.25 : 0.1), radius: hover ? 8 : 3, y: 2)
        .onHover { hover = $0 }
        .animation(.spring(duration: 0.25), value: hover)
        .help(d.isOn ? "Turn off \(d.name)" : "Turn on \(d.name)")
    }
}

/// One button that flips between Built-in Only and Restore Layout. The same action as right-clicking the menu-bar icon.
struct QuickSwitchButton: View {
    @ObservedObject var model: Model
    let onSwitched: () -> Void

    var body: some View {
        let action = model.quickSwitchAction
        Button {
            if model.quickSwitch() { onSwitched() }
        } label: {
            Label(action == .restore ? "Restore Layout" : "Built-in Only",
                  systemImage: action == .restore ? "arrow.uturn.backward" : "laptopcomputer")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .tint(action == .restore ? .accentColor : nil)  // the way back stands out
        .disabled(action == .none)
        .help(help(action))
    }

    private func help(_ action: QuickSwitch) -> String {
        switch action {
        case .builtinOnly: "Turn off every external display and use only the built-in one. Right-click the menu-bar icon to do this in one click."
        case .restore: "Turn back on the displays that were on before Built-in Only. Right-click the menu-bar icon to do this in one click."
        case .none: "Only the built-in display is on."
        }
    }
}

struct LayoutView: View {
    @ObservedObject var model: Model
    let onSwitched: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Displays").font(.headline)
                Text("\(model.displays.filter(\.isOn).count) of \(model.displays.count) on")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                QuickSwitchButton(model: model, onSwitched: onSwitched)
            }
            GeometryReader { geo in
                let union = model.displays.map(\.bounds).reduce(CGRect.null) { $0.union($1) }
                let scale = min(geo.size.width / max(union.width, 1), geo.size.height / max(union.height, 1))
                let ox = (geo.size.width - union.width * scale) / 2
                let oy = (geo.size.height - union.height * scale) / 2
                ForEach(model.displays) { d in
                    DisplayTile(d: d) { model.toggle(d) }
                        .frame(width: max(d.bounds.width * scale - 6, 40), height: max(d.bounds.height * scale - 6, 40))
                        .offset(x: (d.bounds.minX - union.minX) * scale + ox + 3,
                                y: (d.bounds.minY - union.minY) * scale + oy + 3)
                }
            }
            .frame(height: 230)
            .animation(.spring(duration: 0.4), value: model.displays)
            if let e = model.error {
                Label(e, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.red).lineLimit(2)
            }
            HStack {
                Text("Right-click the menu-bar icon for Built-in Only / Restore.\nOff displays reconnect on sleep/wake or re-login.")
                    .font(.caption2).foregroundStyle(.tertiary)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }.controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 440)
    }
}

// MARK: - App

@MainActor final class App: NSObject, NSApplicationDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let popover = NSPopover()
    var model: Model!

    func applicationDidFinishLaunching(_: Notification) {
        model = Model()
        popover.behavior = .transient
        popover.animates = true
        // The popover's display may be the one that just went off, so close it after a switch.
        popover.contentViewController = NSHostingController(rootView: LayoutView(model: model) { [weak self] in
            self?.popover.performClose(nil)
        })
        item.button?.action = #selector(clicked)
        item.button?.target = self
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        item.button?.toolTip = "Click: displays. Right-click: Built-in Only / Restore Layout."
        refreshIcon()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in self?.refreshIcon() }
    }

    func refreshIcon() {
        DispatchQueue.main.async {
            self.item.button?.image = NSImage(systemSymbolName: self.model.builtinOn ? "laptopcomputer" : "laptopcomputer.slash",
                                              accessibilityDescription: "Built-in display")
        }
    }

    @objc func clicked() {
        guard NSApp.currentEvent?.type == .rightMouseUp else { togglePopover(); return }
        popover.performClose(nil)
        model.refresh()
        // Nothing to do, or it failed: open the popover so the reason is visible.
        if !model.quickSwitch() { showPopover() }
    }

    func togglePopover() {
        if popover.isShown { popover.performClose(nil); return }
        model.refresh()
        showPopover()
    }

    func showPopover() {
        guard let button = item.button else { return }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }
}

// MARK: - Self-test (make test)

func selfTest() -> Int32 {
    var failures = 0
    func expect<T: Equatable>(_ got: T, _ want: T, _ what: String) {
        if got != want { failures += 1; print("FAIL \(what): got \(got), want \(want)") }
    }
    let panel: CGDirectDisplayID = 1, a: CGDirectDisplayID = 2, b: CGDirectDisplayID = 3
    // plan
    expect(plan(from: [a, b], to: [panel]), [Change(id: panel, enable: true), Change(id: a, enable: false), Change(id: b, enable: false)],
           "built-in only while the panel is off: panel on and externals off in the same transaction")
    expect(plan(from: [panel, a, b], to: [panel]), [Change(id: a, enable: false), Change(id: b, enable: false)],
           "built-in only while the panel is on")
    expect(plan(from: [panel], to: [a, b]), [Change(id: a, enable: true), Change(id: b, enable: true), Change(id: panel, enable: false)],
           "restore a layout that had the panel off")
    expect(plan(from: [a], to: [a]), [], "already there: nothing to do")
    expect(plan(from: [a], to: []), nil, "turning off the last display is refused")
    // quickSwitch
    func d(_ id: CGDirectDisplayID, builtin: Bool = false, on: Bool) -> Display {
        Display(id: id, name: "", bounds: .zero, builtin: builtin, isMain: false, isOn: on, offByApp: !on)
    }
    expect(nextQuickSwitch([d(panel, builtin: true, on: false), d(a, on: true)], saved: nil), .builtinOnly, "docked, panel off")
    expect(nextQuickSwitch([d(panel, builtin: true, on: true), d(a, on: true)], saved: [a]), .builtinOnly,
           "an external is on again (sleep/wake or by hand): the saved layout is stale")
    expect(nextQuickSwitch([d(panel, builtin: true, on: true), d(a, on: false)], saved: [a]), .restore, "built-in only with a saved layout")
    expect(nextQuickSwitch([d(panel, builtin: true, on: true), d(a, on: false)], saved: nil), .none, "built-in only, nothing to go back to")
    expect(nextQuickSwitch([d(a, on: true)], saved: nil), .none, "no built-in panel known")
    print(failures == 0 ? "self-test passed" : "self-test: \(failures) failed")
    return failures == 0 ? 0 : 1
}

if CommandLine.arguments.contains("--self-test") { exit(selfTest()) }

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = App()
    app.delegate = delegate
    app.run()
}
