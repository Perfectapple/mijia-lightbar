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

/// Brightness + colour temperature pairs for common desk tasks.
struct LightScene: Identifiable {
    let id: String
    let name: String
    let symbol: String
    let ct: Double
    let brightness: Double

    static let all = [
        LightScene(id: "focus", name: "专注", symbol: "scope", ct: 5000, brightness: 80),
        LightScene(id: "read", name: "阅读", symbol: "book", ct: 4000, brightness: 70),
        LightScene(id: "d65", name: "校色", symbol: "paintpalette", ct: 6500, brightness: 60),
        LightScene(id: "night", name: "夜间", symbol: "moon", ct: 2700, brightness: 25),
    ]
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
    @Published var delayOn = false
    @Published var delayRemain = 0
    @Published var hasState = false
    @Published var notice: String?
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
    var onManualBrightness: (() -> Void)?

    private let helper: Helper?
    private var pending: [(String, Any)] = []
    private var inFlight = false
    private var forceRefreshAfterFlush = false
    private var hold: [String: Date] = [:]
    private var lastSync = Date.distantPast
    private var refreshing = false
    private var refreshWaiters: [(Bool) -> Void] = []
    private var noticeToken = 0

    init(helper: Helper?) {
        self.helper = helper
        helper?.onEvent = { [weak self] in self?.handleEvent($0) }
        helper?.onExit = { [weak self] in
            guard let self = self else { return }
            if case .failed = self.phase { return }
            self.phase = .failed("助手进程已退出")
        }
    }

    var device: Device? { devices.first { $0.did == selectedDID } }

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

    func setBrightness(_ v: Double, auto: Bool = false) {
        let c = min(max(v.rounded(), Self.brightnessRange.lowerBound), Self.brightnessRange.upperBound)
        if auto {
            // automation only adjusts a lamp that is already on
            guard isOn else { return }
            brightness = c
            mode = 0
            push([("brightness", Int(c))])
            return
        }
        brightness = c
        mode = 0
        push(turningOn() + [("brightness", Int(c))])
        onManualBrightness?()
    }

    func setCT(_ v: Double, auto: Bool = false) {
        let c = min(max((v / 50).rounded() * 50, Self.ctRange.lowerBound), Self.ctRange.upperBound)
        ct = c
        mode = 0
        if auto {
            push([("ct", Int(c))])
        } else {
            onManualLight?()
            push(turningOn() + [("ct", Int(c))])
        }
    }

    func setMode(_ m: Int) {
        mode = m
        onManualLight?()
        push(turningOn() + [("mode", m)], forceRefresh: true)
    }

    func apply(scene: LightScene) {
        brightness = scene.brightness
        ct = scene.ct
        mode = 0
        onManualLight?()
        push(turningOn() + [("brightness", Int(scene.brightness)), ("ct", Int(scene.ct))])
        onManualBrightness?()
    }

    func isActive(_ scene: LightScene) -> Bool {
        isOn && brightness == scene.brightness && ct == scene.ct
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
            self.setBrightness(self.brightness + delta)
            self.onHUD?(HUDInfo(symbol: "sun.max.fill", text: "\(Int(self.brightness))%",
                                fraction: self.brightness / 100))
        }
    }

    func hotkeyCT(_ delta: Double) {
        whenFresh {
            self.setCT(self.ct + delta)
            let r = Self.ctRange
            self.onHUD?(HUDInfo(symbol: "thermometer.medium", text: "\(Int(self.ct))K",
                                fraction: (self.ct - r.lowerBound) / (r.upperBound - r.lowerBound)))
        }
    }

    /// Toggles between the two desk modes this shortcut is meant for: 电脑 (1) and 办公 (4).
    func hotkeyToggleDeskMode() {
        whenFresh {
            guard self.device?.isBar2 == true else {
                self.onHUD?(HUDInfo(symbol: "exclamationmark.triangle", text: "此灯不支持模式切换", fraction: nil))
                return
            }
            let next = self.mode == 4 ? 1 : 4
            self.setMode(next)
            self.onHUD?(HUDInfo(symbol: next == 1 ? "desktopcomputer" : "briefcase",
                                text: next == 1 ? "电脑模式" : "办公模式", fraction: nil))
        }
    }
}
