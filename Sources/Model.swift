import Combine
import Foundation

struct Device: Identifiable, Equatable {
    let did: String
    let name: String
    let model: String
    let online: Bool
    var id: String { did }
    var isBar2: Bool { model == "xiaomi.light.bar2" }
}

enum Phase: Equatable {
    case starting
    case signedOut
    case login(qr: String?)
    case ready
    case failed(String)
}

struct HUDInfo {
    let symbol: String
    let text: String
    let fraction: Double?
}

enum LightMode {
    static let all: [(id: Int, name: String, symbol: String)] = [
        (1, "电脑", "desktopcomputer"),
        (2, "温馨", "house"),
        (3, "休闲", "cup.and.saucer"),
        (4, "办公", "briefcase"),
    ]
    static func name(_ id: Int) -> String? { all.first { $0.id == id }?.name }
}

enum PanelSettingsPage: String, Identifiable {
    case presets
    var id: String { rawValue }
}

/// Per-mode brightness + colour temperature for the four built-in lamp modes
/// (fixed defaults, not user editable). The lamp reports mode 0 once
/// brightness/ct are overwritten, so the app also keeps `activePresetKey`
/// to remember which tile was chosen.
struct ModePreset: Identifiable, Equatable {
    let id: Int
    let brightness: Double
    let ct: Double

    /// The lamp's own factory defaults for the four built-in modes.
    static let all: [ModePreset] = [
        ModePreset(id: 1, brightness: 50, ct: 2700),
        ModePreset(id: 2, brightness: 60, ct: 3500),
        ModePreset(id: 3, brightness: 50, ct: 4000),
        ModePreset(id: 4, brightness: 100, ct: 4500),
    ]
}

/// Brightness + colour temperature pairs for common desk tasks. The four slots are fixed;
/// name, brightness and colour temperature are editable and persisted in UserDefaults.
struct LightScene: Identifiable, Codable, Equatable {
    let id: String
    var name: String
    let symbol: String
    var ct: Double
    var brightness: Double

    static let all: [LightScene] = [
        LightScene(id: "focus", name: "专注", symbol: "scope", ct: 5000, brightness: 80),
        LightScene(id: "read", name: "阅读", symbol: "book", ct: 4000, brightness: 70),
        LightScene(id: "d65", name: "校色", symbol: "paintpalette", ct: 6500, brightness: 60),
        LightScene(id: "night", name: "夜间", symbol: "moon", ct: 2700, brightness: 25),
    ]

    private static let storageKey = "scenes"

    static func load(from defaults: UserDefaults) -> [LightScene] {
        guard let data = defaults.data(forKey: storageKey),
              let saved = try? JSONDecoder().decode([LightScene].self, from: data) else {
            return all
        }
        // Keep the fixed four slots (and their SF Symbols) even if the stored data is odd.
        return all.map { def in
            guard let s = saved.first(where: { $0.id == def.id }) else { return def }
            return LightScene(id: def.id, name: s.name, symbol: def.symbol, ct: s.ct, brightness: s.brightness)
        }
    }

    static func save(_ scenes: [LightScene], to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(scenes) else { return }
        defaults.set(data, forKey: storageKey)
    }
}

enum CTPreset {
    static let all: [Double] = [2700, 3000, 4000, 5000, 5700, 6500]
}

final class LightModel: ObservableObject {
    static let brightnessRange = 1.0...100.0
    static let ctRange = 2700.0...6500.0

    @Published var phase: Phase = .starting
    @Published var devices: [Device] = []
    @Published var selectedDID: String = UserDefaults.standard.string(forKey: "selectedDID") ?? ""
    @Published var isOn = false
    @Published var brightness: Double = 50
    @Published var ct: Double = 4000
    @Published var mode = 0
    /// Presets the ⌃⌥⌘9 shortcut cycles through, in canonical order (lamp modes, then scenes).
    @Published var cycleKeys: [String] {
        didSet { settingsDefaults.set(cycleKeys, forKey: "cycleKeys") }
    }
    @Published var scenes: [LightScene] {
        didSet { LightScene.save(scenes, to: settingsDefaults) }
    }
    /// The preset the user last applied (or the lamp reports). This, not the cloud readback,
    /// drives the tile highlight: the lamp resets its mode to 0 as soon as brightness/ct change.
    @Published var activePresetKey: String? = nil
    @Published var delayOn = false
    @Published var delayRemain = 0
    @Published var hasState = false
    @Published var notice: String?
    @Published var settingsPage: PanelSettingsPage?
    @Published var hotkeysEnabled: Bool = UserDefaults.standard.object(forKey: "hotkeys") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(hotkeysEnabled, forKey: "hotkeys")
            onHotkeysChanged?()
        }
    }

    @Published var showInDock: Bool = UserDefaults.standard.bool(forKey: "showInDock") {
        didSet {
            UserDefaults.standard.set(showInDock, forKey: "showInDock")
            onDockChanged?()
        }
    }

    var onDockChanged: (() -> Void)?
    var onHUD: ((HUDInfo) -> Void)?
    var onHotkeysChanged: (() -> Void)?
    var onNeedsAttention: (() -> Void)?
    /// The user changed the light by hand (as opposed to automation).
    var onManualLight: (() -> Void)?
    /// The user picked a brightness by hand (slider, steppers, shortcuts, scenes).
    var onManualBrightness: ((Double) -> Void)?

    private let helper: Helper?
    private let settingsDefaults: UserDefaults
    private var pending: [(String, Any)] = []
    private var inFlight = false
    private var forceRefreshAfterFlush = false
    private var hold: [String: Date] = [:]
    private var lastSync = Date.distantPast
    private var refreshing = false
    private var refreshWaiters: [(Bool) -> Void] = []
    private var noticeToken = 0

    /// Every preset the shortcut can cycle through: the four lamp modes, then the four scenes.
    static let allCycleKeys: [String] = LightMode.all.map { "mode:\($0.id)" } + LightScene.all.map { "scene:\($0.id)" }

    private static func loadCycleKeys(from defaults: UserDefaults) -> [String] {
        guard let saved = defaults.stringArray(forKey: "cycleKeys") else { return allCycleKeys }
        let picked = Set(saved)
        let kept = allCycleKeys.filter { picked.contains($0) }
        return kept.isEmpty ? allCycleKeys : kept
    }

    init(helper: Helper?, settingsDefaults: UserDefaults = .standard) {
        self.helper = helper
        self.settingsDefaults = settingsDefaults
        let pair = Self.loadCycleKeys(from: settingsDefaults)
        self.cycleKeys = pair
        self.scenes = LightScene.load(from: settingsDefaults)
        helper?.onEvent = { [weak self] in self?.handleEvent($0) }
        helper?.onExit = { [weak self] in
            guard let self = self else { return }
            if case .failed = self.phase { return }
            self.phase = .failed("助手进程已退出")
        }
    }

    var device: Device? { devices.first { $0.did == selectedDID } }

    // MARK: Presets (shared by the panel tiles and the shortcut cycle)

    /// One row in the settings list: a lamp mode or a scene, addressed by key.
    struct CycleEntry: Identifiable {
        let key: String
        let symbol: String
        let name: String
        var id: String { key }
    }

    var cycleEntries: [CycleEntry] {
        Self.allCycleKeys.map { key in
            CycleEntry(key: key, symbol: presetSymbol(key), name: presetName(key))
        }
    }

    func presetName(_ key: String) -> String {
        if key.hasPrefix("mode:"), let id = Int(key.dropFirst(5)), let n = LightMode.name(id) { return n }
        if key.hasPrefix("scene:") {
            let id = String(key.dropFirst(6))
            if let s = scenes.first(where: { $0.id == id }) { return s.name }
        }
        return "预设"
    }

    func presetSymbol(_ key: String) -> String {
        if key.hasPrefix("mode:"), let id = Int(key.dropFirst(5)) {
            return LightMode.all.first { $0.id == id }?.symbol ?? "lightbulb"
        }
        if key.hasPrefix("scene:") {
            let id = String(key.dropFirst(6))
            if let s = scenes.first(where: { $0.id == id }) { return s.symbol }
        }
        return "lightbulb"
    }

    /// The preset currently in effect, if any (lamp-mode highlight first, then an exact scene match).
    var resolvedPresetKey: String? {
        guard isOn else { return nil }
        if let k = activePresetKey { return k }
        if mode > 0 { return "mode:\(mode)" }
        let b = Self.clampBrightness(brightness)
        let c = Self.clampCT(ct)
        if let mp = ModePreset.all.first(where: { $0.brightness == b && $0.ct == c }) {
            return "mode:\(mp.id)"
        }
        if let sc = scenes.first(where: { isActive($0) }) { return "scene:\(sc.id)" }
        return nil
    }

    func setCycleEnabled(_ key: String, _ enabled: Bool) {
        var picked = Set(cycleKeys)
        if enabled { picked.insert(key) } else { picked.remove(key) }
        if picked.isEmpty { picked.insert(key) }
        cycleKeys = Self.allCycleKeys.filter { picked.contains($0) }
    }

    func resetCycle() { cycleKeys = Self.allCycleKeys }

    func applyPreset(key: String) {
        if key.hasPrefix("mode:"), let id = Int(key.dropFirst(5)),
           let mp = ModePreset.all.first(where: { $0.id == id }) {
            apply(modePreset: mp)
            return
        }
        if key.hasPrefix("scene:") {
            let id = String(key.dropFirst(6))
            if let sc = scenes.first(where: { $0.id == id }) { apply(scene: sc) }
        }
    }

    // MARK: Lifecycle

    func boot() {
        guard let helper = helper else { return }
        phase = .starting
        if let reason = helper.start() { phase = .failed(reason) }
    }

    func retry() {
        guard let helper = helper else { return }
        if case .failed = phase, helper.start() == nil { phase = .starting; return }
        checkStatus()
    }

    private func handleEvent(_ e: [String: Any]) {
        switch e["event"] as? String {
        case "ready":
            checkStatus()
        case "fatal":
            phase = .failed(e["error"] as? String ?? "助手启动失败")
        case "qr":
            if case .login = phase { phase = .login(qr: e["url"] as? String) }
        case "login":
            guard case .login = phase else { return }
            if (e["ok"] as? Bool) == true {
                phase = .starting
                loadDevices()
            } else {
                phase = .signedOut
                show(notice: e["error"] as? String ?? "登录失败")
            }
        default:
            break
        }
    }

    private func checkStatus() {
        phase = .starting
        helper?.send("status") { [weak self] res in
            guard let self = self else { return }
            switch res {
            case .success(let any):
                if ((any as? [String: Any])?["signedIn"] as? Bool) == true {
                    self.loadDevices()
                } else {
                    self.phase = .signedOut
                    self.onNeedsAttention?()
                }
            case .failure(let e):
                self.phase = .failed(e.text)
            }
        }
    }

    func loadDevices() {
        helper?.send("devices") { [weak self] res in
            guard let self = self else { return }
            switch res {
            case .success(let any):
                let list = (any as? [[String: Any]] ?? []).map {
                    Device(did: $0["did"] as? String ?? "", name: $0["name"] as? String ?? "灯",
                           model: $0["model"] as? String ?? "", online: $0["online"] as? Bool ?? true)
                }
                self.devices = list
                guard let first = list.first else {
                    self.phase = .failed("这个米家账号下没有找到灯具")
                    return
                }
                if self.device == nil { self.select(first.did, refresh: false) }
                self.phase = .ready
                self.refresh(force: true)
            case .failure(.authRequired):
                self.phase = .signedOut
                self.onNeedsAttention?()
            case .failure(let e):
                self.phase = .failed(e.text)
            }
        }
    }

    // MARK: Login

    func login() {
        phase = .login(qr: nil)
        helper?.send("login")
    }

    func cancelLogin() {
        helper?.send("cancelLogin")
        phase = .signedOut
    }

    func logout() {
        helper?.send("logout") { [weak self] _ in
            self?.devices = []
            self?.hasState = false
            self?.phase = .signedOut
        }
    }

    // MARK: State

    func select(_ did: String, refresh doRefresh: Bool = true) {
        selectedDID = did
        UserDefaults.standard.set(did, forKey: "selectedDID")
        hasState = false
        hold = [:]
        pending = []
        if doRefresh { refresh(force: true) }
    }

    func refresh(force: Bool = false, then: ((Bool) -> Void)? = nil) {
        guard phase == .ready, let dev = device, let helper = helper else {
            then?(false)
            return
        }
        if refreshing {
            // a read is already on its way: share its result
            if let then = then { refreshWaiters.append(then) }
            return
        }
        refreshing = true
        helper.send("state", ["did": dev.did, "model": dev.model]) { [weak self] res in
            guard let self = self else { return }
            self.refreshing = false
            var ok = false
            switch res {
            case .success(let any):
                if let d = any as? [String: Any] { self.apply(d, force: force); ok = true }
            case .failure(let e):
                self.handle(e)
            }
            then?(ok)
            let waiters = self.refreshWaiters
            self.refreshWaiters = []
            waiters.forEach { $0(ok) }
        }
    }

    /// Called while the panel is open; skips work when a change is still on its way to the lamp.
    func poll() {
        guard !inFlight, pending.isEmpty else { return }
        refresh()
    }

    func apply(_ d: [String: Any], force: Bool = false) {
        let now = Date()
        func free(_ k: String) -> Bool { force || (hold[k] ?? .distantPast) < now }
        if let v = d["on"] as? Bool, free("on"), isOn != v { isOn = v }
        if let v = (d["brightness"] as? NSNumber)?.doubleValue, free("brightness"), brightness != v { brightness = v }
        if let v = (d["ct"] as? NSNumber)?.doubleValue, free("ct"), ct != v { ct = v }
        if let v = (d["mode"] as? NSNumber)?.intValue, free("mode"), mode != v { mode = v }
        if let v = (d["mode"] as? NSNumber)?.intValue, free("mode"), v > 0 {
            // the lamp stays in that mode until brightness/ct are overwritten (then it reports 0)
            activePresetKey = "mode:\(v)"
        }
        if let v = d["delay"] as? Bool, free("delay"), delayOn != v { delayOn = v }
        if let v = (d["delayRemain"] as? NSNumber)?.intValue, delayRemain != v { delayRemain = v }
        if !hasState { hasState = true }
        lastSync = now
    }

    private func handle(_ e: HelperError) {
        switch e {
        case .authRequired:
            phase = .signedOut
            onNeedsAttention?()
        case .message(let m):
            show(notice: m)
        }
    }

    func show(notice text: String) {
        notice = text
        noticeToken += 1
        let token = noticeToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            if self?.noticeToken == token { self?.notice = nil }
        }
    }

    // MARK: Sending changes

    /// Changes are coalesced: one request is in flight at a time and the newest value of each
    /// property wins, so dragging a slider never queues up stale values.
    private func push(_ items: [(String, Any)], forceRefresh: Bool = false) {
        let until = Date().addingTimeInterval(2.5)
        for (k, v) in items {
            hold[k] = until
            if let i = pending.firstIndex(where: { $0.0 == k }) {
                pending[i].1 = v
            } else {
                pending.append((k, v))
            }
        }
        if forceRefresh { forceRefreshAfterFlush = true }
        flush()
    }

    private func flush() {
        guard !inFlight, !pending.isEmpty, let dev = device, let helper = helper else { return }
        let batch = pending
        pending = []
        inFlight = true
        helper.send("set", ["did": dev.did, "values": batch.map { [$0.0, $0.1] }]) { [weak self] res in
            guard let self = self else { return }
            self.inFlight = false
            if case .failure(let e) = res {
                self.pending = []
                self.hold = [:]
                self.forceRefreshAfterFlush = false
                self.handle(e)
                self.refresh(force: true)
                return
            }
            if !self.pending.isEmpty {
                self.flush()
                return
            }
            let force = self.forceRefreshAfterFlush
            self.forceRefreshAfterFlush = false
            DispatchQueue.main.asyncAfter(deadline: .now() + (force ? 0.8 : 1.2)) { [weak self] in
                guard let self = self, !self.inFlight, self.pending.isEmpty else { return }
                if force { self.hold = [:] }
                self.refresh(force: force)
            }
        }
    }

    private func turningOn() -> [(String, Any)] {
        if isOn { return [] }
        isOn = true
        return [("on", true)]
    }

    func setPower(_ on: Bool) {
        isOn = on
        push([("on", on)])
    }

    /// Used by automation: never counts as a manual change.
    func autoPower(_ on: Bool, ct target: Double? = nil, brightness level: Double? = nil) {
        isOn = on
        activePresetKey = nil
        var items: [(String, Any)] = [("on", on)]
        if on, let t = target {
            ct = t
            items.append(("ct", Int(t)))
        }
        if on, let b = level {
            brightness = b
            items.append(("brightness", Int(b)))
        }
        push(items, forceRefresh: true)
    }

    func togglePower() { setPower(!isOn) }

    func setBrightness(_ v: Double, auto: Bool = false, animated: Bool = false) {
        let c = Self.clampBrightness(v)
        if auto {
            // automation only adjusts a lamp that is already on
            guard isOn else { return }
            cancelGlide()
            brightness = c
            mode = 0
            push([("brightness", Int(c))])
            return
        }
        mode = 0
        activePresetKey = nil
        if animated {
            push(turningOn())
            glideLight(toBrightness: c, ct: ct)
        } else {
            cancelGlide()
            brightness = c
            push(turningOn() + [("brightness", Int(c))])
        }
        onManualBrightness?(c)
    }

    func setCT(_ v: Double, auto: Bool = false, animated: Bool = false) {
        let c = Self.clampCT(v)
        mode = 0
        if auto {
            cancelGlide()
            ct = c
            push([("ct", Int(c))])
            return
        }
        activePresetKey = nil
        onManualLight?()
        if animated {
            push(turningOn())
            glideLight(toBrightness: brightness, ct: c)
        } else {
            cancelGlide()
            ct = c
            push(turningOn() + [("ct", Int(c))])
        }
    }

    func setMode(_ m: Int) {
        mode = m
        activePresetKey = "mode:\(m)"
        onManualLight?()
        push(turningOn() + [("mode", m)], forceRefresh: true)
    }

    /// Applies a lamp-mode preset as a fade to its brightness and colour temperature.
    /// The mode command itself is deliberately not sent: the lamp would snap straight to that
    /// mode and then be dragged back through the fade. The preset values are identical to the
    /// lamp's own mode defaults, so the result is the same light without the flicker.
    func apply(modePreset mp: ModePreset) {
        guard LightMode.name(mp.id) != nil else { return }
        let b = Self.clampBrightness(mp.brightness)
        let c = Self.clampCT(mp.ct)
        mode = mp.id
        activePresetKey = "mode:\(mp.id)"
        onManualLight?()
        onManualBrightness?(b)
        push(turningOn())
        glideLight(toBrightness: b, ct: c)
    }

    func isActive(modePreset mp: ModePreset) -> Bool {
        isOn && activePresetKey == "mode:\(mp.id)"
    }

    func apply(scene: LightScene) {
        let b = Self.clampBrightness(scene.brightness)
        let c = Self.clampCT(scene.ct)
        mode = 0
        activePresetKey = "scene:\(scene.id)"
        onManualLight?()
 onManualBrightness?(b)
        push(turningOn())
        glideLight(toBrightness: b, ct: c)
    }

    func isActive(_ scene: LightScene) -> Bool {
        let b = min(max(scene.brightness.rounded(), Self.brightnessRange.lowerBound), Self.brightnessRange.upperBound)
        let c = min(max((scene.ct / 50).rounded() * 50, Self.ctRange.lowerBound), Self.ctRange.upperBound)
        return isOn && (activePresetKey == "scene:\(scene.id)" || (brightness == b && ct == c))
    }

    // MARK: Smooth transitions

    /// A running ease-in-out glide of brightness and colour temperature.
    private struct Glide {
        let fromB: Double, fromC: Double
        let toB: Double, toC: Double
        let start: Date
        let duration: TimeInterval
    }

    private var glide: Glide?
    private var glideTimer: Timer?
    private var lastSentB = -1
    private var lastSentC = -1

    static func clampBrightness(_ v: Double) -> Double {
        min(max(v.rounded(), brightnessRange.lowerBound), brightnessRange.upperBound)
    }

    static func clampCT(_ v: Double) -> Double {
        min(max((v / 50).rounded() * 50, ctRange.lowerBound), ctRange.upperBound)
    }

    /// Stops a glide in progress (a manual drag takes over instantly).
    func cancelGlide() {
        glideTimer?.invalidate()
        glideTimer = nil
        glide = nil
    }

    /// Moves the lamp to the target through a short series of steps instead of one jump, so the
    /// change reads as a fade. Long hops take proportionally longer; small nudges stay quick.
    func glideLight(toBrightness targetB: Double, ct targetC: Double, extraDelay: TimeInterval = 0) {
        let b0 = brightness, c0 = ct
        let b1 = Self.clampBrightness(targetB)
        let c1 = Self.clampCT(targetC)
        cancelGlide()
        lastSentB = Int(b0)
        lastSentC = Int(c0)

        let span = max(abs(b1 - b0) / 100, abs(c1 - c0) / 3800)
        if span < 0.004 {
            brightness = b1
            ct = c1
            push([("brightness", Int(b1)), ("ct", Int(c1))])
            return
        }
        let duration = min(2.8, 0.5 + 2.2 * span)
        glide = Glide(fromB: b0, fromC: c0, toB: b1, toC: c1,
                      start: Date().addingTimeInterval(extraDelay), duration: duration)
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            self?.stepGlide()
        }
        RunLoop.main.add(timer, forMode: .common)
        glideTimer = timer
    }

    private func stepGlide() {
        guard let g = glide else { cancelGlide(); return }
        let elapsed = Date().timeIntervalSince(g.start)
        if elapsed < 0 { return }
        let p = min(1, elapsed / g.duration)
        let e = p * p * (3 - 2 * p)
        let b = g.fromB + (g.toB - g.fromB) * e
        let c = g.fromC + (g.toC - g.fromC) * e
        brightness = b.rounded()
        ct = Self.clampCT(c)
        sendGlideStep()
        if p >= 1 {
            cancelGlide()
            brightness = g.toB
            ct = g.toC
            if Int(g.toB) != lastSentB || Int(g.toC) != lastSentC {
                lastSentB = Int(g.toB)
                lastSentC = Int(g.toC)
                push([("brightness", Int(g.toB)), ("ct", Int(g.toC))], forceRefresh: true)
            }
        }
    }

    /// Only sends when the rounded value actually moved, so a glide costs a handful of requests.
    private func sendGlideStep() {
        let b = Int(brightness), c = Int(ct)
        var items: [(String, Any)] = []
        if b != lastSentB { items.append(("brightness", b)); lastSentB = b }
        if c != lastSentC { items.append(("ct", c)); lastSentC = c }
        guard !items.isEmpty else { return }
        mode = 0
        push(items)
    }

    // MARK: Editable settings

    func resetScenes() {
        scenes = LightScene.all
    }

    func resetScene(id: String) {
        guard let i = scenes.firstIndex(where: { $0.id == id }),
              let def = LightScene.all.first(where: { $0.id == id }) else { return }
        scenes[i] = def
    }

    /// Clamp hand-edited values and fall back to the default name when the field is empty.
    func normalizeScenes() {
        var out = scenes
        for i in out.indices {
            let def = LightScene.all.first { $0.id == out[i].id } ?? LightScene.all[i]
            let name = out[i].name.trimmingCharacters(in: .whitespacesAndNewlines)
            out[i].name = name.isEmpty ? def.name : String(name.prefix(8))
            out[i].brightness = min(max(out[i].brightness.rounded(), Self.brightnessRange.lowerBound), Self.brightnessRange.upperBound)
            out[i].ct = min(max((out[i].ct / 50).rounded() * 50, Self.ctRange.lowerBound), Self.ctRange.upperBound)
        }
        if out != scenes { scenes = out }
    }

    /// minutes == nil cancels the timer.
    func setDelay(_ minutes: Int?) {
        if let m = minutes {
            delayOn = true
            delayRemain = m
            push(turningOn() + [("delayTime", m), ("delay", true)], forceRefresh: true)
        } else {
            delayOn = false
            delayRemain = 0
            push([("delay", false)], forceRefresh: true)
        }
    }

    // MARK: Shortcuts

    private func whenFresh(_ body: @escaping () -> Void) {
        guard phase == .ready, device != nil else {
            onHUD?(HUDInfo(symbol: "exclamationmark.triangle", text: "挂灯未连接", fraction: nil))
            onNeedsAttention?()
            return
        }
        if hasState, Date().timeIntervalSince(lastSync) < 20 || inFlight || !pending.isEmpty {
            body()
        } else {
            refresh(force: true) { [weak self] _ in
                if self?.hasState == true { body() }
            }
        }
    }

    func hotkeyToggle() {
        whenFresh {
            self.togglePower()
            self.onHUD?(HUDInfo(symbol: self.isOn ? "lightbulb.fill" : "lightbulb.slash",
                                text: self.isOn ? "已开灯" : "已关灯", fraction: nil))
        }
    }

    func hotkeyBrightness(_ delta: Double) {
        whenFresh {
            let target = Self.clampBrightness(self.brightness + delta)
            self.setBrightness(target, animated: true)
            self.onHUD?(HUDInfo(symbol: "sun.max.fill", text: "\(Int(target))%",
                                fraction: target / 100))
        }
    }

    func hotkeyCT(_ delta: Double) {
        whenFresh {
            let target = Self.clampCT(self.ct + delta)
            self.setCT(target, animated: true)
            let r = Self.ctRange
            self.onHUD?(HUDInfo(symbol: "thermometer.medium", text: "\(Int(target))K",
                                fraction: (target - r.lowerBound) / (r.upperBound - r.lowerBound)))
        }
    }

    /// Cycles through the presets ticked in settings (所有灯内预设 + 场景预设 by default).
    func cyclePreset() {
        whenFresh {
            guard self.device?.isBar2 == true else {
                self.onHUD?(HUDInfo(symbol: "exclamationmark.triangle", text: "此灯不支持预设切换", fraction: nil))
                return
            }
            let keys = self.cycleKeys.isEmpty ? Self.allCycleKeys : self.cycleKeys
            let current = self.resolvedPresetKey
            let idx = current.flatMap { keys.firstIndex(of: $0) } ?? -1
            let next = keys[(idx + 1) % keys.count]
            self.applyPreset(key: next)
            let info = self.cycleEntries.first { $0.key == next }
            self.onHUD?(HUDInfo(symbol: info?.symbol ?? "lightbulb",
                                text: info?.name ?? "切换预设", fraction: nil))
        }
    }
}
