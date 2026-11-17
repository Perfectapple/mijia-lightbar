import AppKit
import Combine
import CoreGraphics
import Foundation
import IOKit.pwr_mgt
import SystemConfiguration

/// Presence-driven behaviour: light on when the Mac is opened, off when the user leaves,
/// and a colour temperature that follows the time of day.
///
/// "Presence" is inferred without a camera: screen lock, display sleep, system sleep, and
/// keyboard/mouse idle time (ignored while a video or call keeps the display awake).
final class Automation: ObservableObject {
    @Published var onWake: Bool {
        didSet {
            store(onWake, "auto.onWake")
            // "Light on when the computer is opened" needs the app to start with the Mac.
            if live, onWake, !LoginItem.enabled, !LoginItem.declinedByUser { LoginItem.set(true) }
        }
    }
    @Published var offAway: Bool { didSet { store(offAway, "auto.offAway") } }
    @Published var idleMinutes: Int { didSet { store(idleMinutes, "auto.idleMinutes") } }
    @Published var circadian: Bool {
        didSet {
            store(circadian, "auto.circadian")
            if circadian { resumeCircadian() }
        }
    }
    /// Brightness follows the room light measured by the Mac's ambient light sensor.
    @Published var ambient: Bool {
        didSet {
            store(ambient, "auto.ambient")
            if ambient { beginAmbient() } else { lux = nil }
        }
    }
    /// Smoothed room light in lux; nil while the sensor cannot be read.
    @Published private(set) var lux: Double?
    @Published private(set) var ambientUnavailable = false
    @Published var onlyHomeNetwork: Bool { didSet { store(onlyHomeNetwork, "auto.onlyHome"); checkNetwork() } }
    @Published private(set) var homeNetworks: [String]
    @Published private(set) var atHome = true
    @Published private(set) var pausedUntil: Date?

    static let idleChoices = [3, 5, 10, 15, 30]

    private weak var model: LightModel?
    private let live: Bool
    private var timer: Timer?
    private var bag = Set<AnyCancellable>()

    private enum Away { case idle, locked }
    private var away: Away?
    private var turnedOffByUs = false
    private var lastAutoCT: Double?
    private var lastSync = Date.distantPast

    private let sensor = AmbientLight()
    private var luxSmooth: Double?
    private var ambientOffset: Double
    private var lastAutoBrightness: Double?
    private var lastAmbientApply = Date.distantPast
    private var launched = false

    init(model: LightModel, live: Bool = true) {
        let d = UserDefaults.standard
        // Everything is opt-in: nothing touches the lamp by itself until the user switches it on.
        onWake = d.object(forKey: "auto.onWake") as? Bool ?? false
        offAway = d.object(forKey: "auto.offAway") as? Bool ?? false
        idleMinutes = d.object(forKey: "auto.idleMinutes") as? Int ?? 10
        circadian = d.object(forKey: "auto.circadian") as? Bool ?? false
        ambient = d.object(forKey: "auto.ambient") as? Bool ?? false
        ambientOffset = d.object(forKey: "auto.ambientOffset") as? Double ?? 0
        onlyHomeNetwork = d.object(forKey: "auto.onlyHome") as? Bool ?? true
        homeNetworks = d.stringArray(forKey: "auto.homeNetworks") ?? []
        self.model = model
        self.live = live
        if !live {
            // previews and tests show the section switched on
            onWake = true
            offAway = true
            circadian = true
            ambient = true
        }
    }

    private func store(_ v: Any, _ key: String) {
        if live { UserDefaults.standard.set(v, forKey: key) }
    }

    var enabled: Bool { onWake || offAway || circadian || ambient }
    private var usable: Bool { model?.phase == .ready && (atHome || !onlyHomeNetwork) }
    var circadianPaused: Bool { pausedUntil.map { $0 > Date() } ?? false }

    // MARK: Lifecycle

    func start() {
        guard live, let model = model else { return }
        model.onManualLight = { [weak self] in self?.manualChange() }
        model.onManualBrightness = { [weak self] in
            guard let self = self, self.ambient else { return }
            self.learn(model.brightness)
        }

        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(self, selector: #selector(wentAway), name: NSWorkspace.willSleepNotification, object: nil)
        ws.addObserver(self, selector: #selector(wentAway), name: NSWorkspace.screensDidSleepNotification, object: nil)
        ws.addObserver(self, selector: #selector(cameBack), name: NSWorkspace.didWakeNotification, object: nil)
        ws.addObserver(self, selector: #selector(cameBack), name: NSWorkspace.screensDidWakeNotification, object: nil)
        let dn = DistributedNotificationCenter.default()
        dn.addObserver(self, selector: #selector(wentAway), name: .init("com.apple.screenIsLocked"), object: nil)
        dn.addObserver(self, selector: #selector(cameBack), name: .init("com.apple.screenIsUnlocked"), object: nil)

        // First state read after launch counts as "the computer was just opened".
        model.$hasState.filter { $0 }.first().receive(on: DispatchQueue.main).sink { [weak self] _ in
            guard let self = self, !self.launched else { return }
            self.launched = true
            self.lastSync = Date()
            // Mode already on but never taught (first run after an update): start from the
            // brightness the lamp has now instead of jumping to the default curve.
            if self.ambient, UserDefaults.standard.object(forKey: "auto.ambientOffset") == nil, model.isOn {
                self.learn(model.brightness)
            }
            self.checkNetwork { self.arrive(force: true) }
        }.store(in: &bag)

        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = 1
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    // MARK: Presence

    static func idleSeconds() -> Double {
        // ~0 = any input event type
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    /// True while a video, call or presentation keeps the display awake: the user is there, just not typing.
    /// Blanket keep-awake holders (remote-desktop servers, caffeinate-style tools) are not presence:
    /// only regular apps and browser media helpers count, and only for holds younger than four hours.
    static func displayHeldAwake() -> Bool {
        var dict: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&dict) == kIOReturnSuccess,
              let all = dict?.takeRetainedValue() as NSDictionary? else { return false }
        for (key, value) in all {
            guard let pid = (key as? NSNumber)?.int32Value, let list = value as? [[String: Any]] else { continue }
            for a in list {
                guard (a["AssertType"] as? String) == "PreventUserIdleDisplaySleep" else { continue }
                if let start = a["AssertStartWhen"] as? Date, Date().timeIntervalSince(start) > 4 * 3600 { continue }
                let name = a["Process Name"] as? String ?? ""
                let regular = NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular
                let media = ["WebKit", "Safari", "Helper", "Graphics and Media"].contains { name.contains($0) }
                if regular || media { return true }
            }
        }
        return false
    }

    private func tick() {
        guard launched, let model = model else { return }
        let idle = Automation.idleSeconds()

        if away == .idle, idle < 5 {
            arrive()
            return
        }
        if away == nil, offAway, usable, idle >= Double(idleMinutes * 60), !Automation.displayHeldAwake() {
            away = .idle
            model.refresh(force: true) { [weak self] ok in
                guard let self = self, ok, self.away != nil, model.isOn else { return }
                self.turnedOffByUs = true
                model.autoPower(false)
            }
            return
        }
        if let p = pausedUntil, p <= Date() { pausedUntil = nil }
        if away == nil { sampleAmbient() }

        // Every 5 minutes while present: keep the known state fresh and follow the day curve.
        guard away == nil, enabled, Date().timeIntervalSince(lastSync) >= 300 else { return }
        lastSync = Date()
        checkNetwork { [weak self] in
            guard let self = self, self.usable else { return }
            model.refresh { ok in if ok { self.followDay() } }
        }
    }

    @objc private func wentAway(_ note: Notification) {
        guard launched else { return }
        let wasAway = away != nil
        away = .locked
        guard !wasAway, offAway, usable, let model = model, model.hasState, model.isOn else { return }
        // No time for a read before sleep: act on the last known state.
        turnedOffByUs = true
        model.autoPower(false)
    }

    @objc private func cameBack(_ note: Notification) {
        guard launched, away != nil else { return }
        arrive()
    }

    private func arrive(force: Bool = false) {
        guard force || away != nil else { return }
        away = nil
        luxSmooth = ambient ? sensor.lux() : nil  // the room may have changed while away
        let restore = turnedOffByUs
        turnedOffByUs = false
        guard onWake || restore else { return }
        turnOn(triesLeft: 5)
    }

    /// After wake the network needs a moment, so this retries for about 20 seconds.
    private func turnOn(triesLeft: Int) {
        guard let model = model, away == nil else { return }
        let retry = { [weak self] in
            guard triesLeft > 0 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { self?.turnOn(triesLeft: triesLeft - 1) }
        }
        checkNetwork { [weak self] in
            guard let self = self, self.away == nil else { return }
            guard model.phase == .ready else { return }
            guard self.atHome || !self.onlyHomeNetwork else { retry(); return }
            model.refresh(force: true) { ok in
                guard ok else { retry(); return }
                guard self.away == nil else { return }
                self.lastSync = Date()
                if model.isOn {
                    self.followDay()
                } else {
                    var ctTarget: Double?
                    if self.circadian, !self.circadianPaused {
                        ctTarget = Automation.dayCT(at: Date())
                        self.lastAutoCT = ctTarget
                    }
                    var level: Double?
                    if self.ambient, let lux = self.luxSmooth {
                        level = AmbientCurve.target(lux: lux, offset: self.ambientOffset)
                        self.lastAutoBrightness = level
                    }
                    model.autoPower(true, ct: ctTarget, brightness: level)
                }
            }
        }
    }

    // MARK: Brightness from room light

    private func beginAmbient() {
        guard live else { return }
        luxSmooth = sensor.lux()
        lux = luxSmooth?.rounded()
        ambientUnavailable = luxSmooth == nil
        lastAmbientApply = .distantPast
        // Switching the mode on keeps the brightness the user has now and follows the room from there.
        if let m = model, m.isOn, m.hasState { learn(m.brightness) }
    }

    /// Called every two seconds while the user is present.
    private func sampleAmbient() {
        guard ambient else { return }
        guard let raw = sensor.lux() else {
            if !ambientUnavailable { ambientUnavailable = true }
            if lux != nil { lux = nil }
            luxSmooth = nil
            return
        }
        if ambientUnavailable { ambientUnavailable = false }
        // Exponential smoothing with a time constant of about 30 s: a passing shadow or a hand
        // over the sensor does not move the lamp.
        let s = luxSmooth.map { $0 + (raw - $0) * 0.07 } ?? raw
        luxSmooth = s
        if let shown = lux {
            if abs(s - shown) >= max(3, shown * 0.05) { lux = s.rounded() }
        } else {
            lux = s.rounded()
        }
        if Date().timeIntervalSince(lastAmbientApply) >= 20 { followAmbient() }
    }

    private func followAmbient() {
        guard ambient, usable, away == nil, let model = model, model.isOn, model.hasState,
              let s = luxSmooth else { return }
        // 6 points of hysteresis keeps small drifts in daylight from nudging the lamp.
        guard abs(AmbientCurve.target(lux: s, offset: ambientOffset) - model.brightness) >= 6 else { return }
        lastAmbientApply = Date()
        model.refresh(force: true) { [weak self] ok in
            guard let self = self, ok, model.isOn, self.away == nil, let s = self.luxSmooth else { return }
            // Brightness changed outside the app (remote knob, Mi Home): take it as the new preference.
            if let last = self.lastAutoBrightness, abs(model.brightness - last) > 3 {
                self.learn(model.brightness)
                return
            }
            let t = AmbientCurve.target(lux: s, offset: self.ambientOffset)
            guard abs(t - model.brightness) >= 6 else { return }
            self.lastAutoBrightness = t
            model.setBrightness(t, auto: true)
        }
    }

    /// A brightness picked by hand teaches the curve: the same room light gives this level from now on.
    private func learn(_ chosen: Double) {
        lastAutoBrightness = chosen
        guard let s = luxSmooth ?? sensor.lux() else { return }
        ambientOffset = AmbientCurve.offset(lux: s, chosen: chosen)
        store(ambientOffset, "auto.ambientOffset")
    }

    var ambientTarget: Double? { luxSmooth.map { AmbientCurve.target(lux: $0, offset: ambientOffset) } }

    // MARK: Colour temperature through the day

    /// Neutral-cool light for daytime alertness, warming from late afternoon, and no more than
    /// about 3000 K in the last hours before sleep, which is the usual circadian-lighting guidance.
    static func dayCT(at date: Date) -> Double {
        let c = Calendar.current.dateComponents([.hour, .minute], from: date)
        let h = Double(c.hour ?? 12) + Double(c.minute ?? 0) / 60
        let pts: [(Double, Double)] = [
            (0, 2700), (6, 2700), (7, 3500), (9, 5000), (16, 5000), (19, 4000), (21, 3200), (22.5, 2700), (24, 2700),
        ]
        for i in 1..<pts.count where h <= pts[i].0 {
            let (h0, k0) = pts[i - 1], (h1, k1) = pts[i]
            let k = k0 + (k1 - k0) * (h - h0) / (h1 - h0)
            return (k / 50).rounded() * 50
        }
        return 2700
    }

    var dayTarget: Double { Automation.dayCT(at: Date()) }

    private func followDay() {
        guard circadian, usable, let model = model, model.isOn, model.hasState else { return }
        guard !circadianPaused else { return }
        // Someone turned the knob on the remote: respect it for a while.
        if let last = lastAutoCT, abs(model.ct - last) > 75 {
            lastAutoCT = nil
            pausedUntil = Date().addingTimeInterval(2 * 3600)
            return
        }
        let t = dayTarget
        lastAutoCT = t
        if abs(model.ct - t) >= 100 { model.setCT(t, auto: true) }
    }

    private func manualChange() {
        lastAutoCT = nil
        if circadian { pausedUntil = Date().addingTimeInterval(2 * 3600) }
    }

    func resumeCircadian() {
        pausedUntil = nil
        lastAutoCT = nil
        guard live, launched, away == nil else { return }
        model?.refresh(force: true) { [weak self] ok in if ok { self?.followDay() } }
    }

    // MARK: Network guard

    /// Routers of the physical interfaces (address + hardware address). VPN and proxy tunnels are
    /// skipped: their gateway is the same wherever the Mac is.
    static func currentNetworks() -> [String] {
        guard let store = SCDynamicStoreCreate(nil, "Lightbar" as CFString, nil, nil),
              let keys = SCDynamicStoreCopyKeyList(store, "State:/Network/Service/.*/IPv4" as CFString) as? [String]
        else { return [] }
        var out: [String] = []
        for key in keys {
            guard let d = SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any],
                  let router = d["Router"] as? String,
                  let ifname = d["InterfaceName"] as? String, ifname.hasPrefix("en") else { continue }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/arp")
            p.arguments = ["-n", router]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            var sig = router
            if (try? p.run()) != nil {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                let text = String(data: data, encoding: .utf8) ?? ""
                if let r = text.range(of: #"([0-9a-f]{1,2}:){5}[0-9a-f]{1,2}"#,
                                      options: [.regularExpression, .caseInsensitive]) {
                    sig += "|" + text[r].lowercased()
                }
            }
            out.append(sig)
        }
        return out.sorted()
    }

    private static func sameNetwork(_ a: String, _ b: String) -> Bool {
        let pa = a.split(separator: "|"), pb = b.split(separator: "|")
        if pa.count == 2, pb.count == 2 { return a == b }
        return pa.first == pb.first
    }

    private static func overlap(_ home: [String], _ now: [String]) -> Bool {
        home.contains { h in now.contains { sameNetwork(h, $0) } }
    }

    private func checkNetwork(then: (() -> Void)? = nil) {
        guard live, onlyHomeNetwork else {
            atHome = true
            then?()
            return
        }
        DispatchQueue.global(qos: .utility).async {
            let now = Automation.currentNetworks()
            DispatchQueue.main.async {
                if self.homeNetworks.isEmpty, !now.isEmpty {
                    // first run: the place where the app was set up is the lamp's place
                    self.homeNetworks = now
                    UserDefaults.standard.set(now, forKey: "auto.homeNetworks")
                }
                self.atHome = Automation.overlap(self.homeNetworks, now)
                then?()
            }
        }
    }

    func rememberCurrentNetwork() {
        DispatchQueue.global(qos: .utility).async {
            let now = Automation.currentNetworks()
            DispatchQueue.main.async {
                guard !now.isEmpty else { return }
                self.homeNetworks = now
                UserDefaults.standard.set(now, forKey: "auto.homeNetworks")
                self.atHome = true
            }
        }
    }

    // MARK: Previews

    func previewState(atHome: Bool, pausedUntil: Date?, lux: Double? = 430) {
        self.atHome = atHome
        self.pausedUntil = pausedUntil
        self.lux = lux
        self.luxSmooth = lux
        self.ambientUnavailable = lux == nil
    }
}
