import AppKit
import SwiftUI

/// Offscreen renders for checking the UI without Screen Recording permission, plus the app icon.
enum DevTools {
    static func renderPreviews(to dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        func model(_ configure: (LightModel) -> Void) -> LightModel {
            let suiteName = "io.github.andyhuo520.lightbar.preview"
            let suite = UserDefaults(suiteName: suiteName)!
            suite.removePersistentDomain(forName: suiteName)
            let m = LightModel(helper: nil, settingsDefaults: suite)
            m.devices = [Device(did: "1", name: "米家显示器挂灯2", model: "xiaomi.light.bar2", online: true)]
            m.selectedDID = "1"
            m.hasState = true
            configure(m)
            return m
        }

        let cases: [(String, LightModel)] = [
            ("on", model { $0.phase = .ready; $0.isOn = true; $0.brightness = 62; $0.ct = 4300; $0.mode = 1; $0.activePresetKey = "mode:1" }),
            ("off", model { $0.phase = .ready; $0.isOn = false; $0.brightness = 30; $0.ct = 2700; $0.mode = 0 }),
            ("delay-notice", model {
                $0.phase = .ready; $0.isOn = true; $0.brightness = 100; $0.ct = 6500; $0.mode = 4
                $0.delayOn = true; $0.delayRemain = 15; $0.notice = "设备操作超时"
            }),
            ("signed-out", model { $0.phase = .signedOut }),
            ("login", model { $0.phase = .login(qr: "https://account.xiaomi.com/mock-login?ticket=lightbar-demo-0123456789") }),
            ("failed", model { $0.phase = .failed("这个米家账号下没有找到灯具") }),
        ]

        for (name, m) in cases {
            for dark in [false, true] {
                let auto = Automation(model: m, live: false)
                if name == "delay-notice" {
                    auto.previewState(atHome: false, pausedUntil: Date().addingTimeInterval(5400), lux: nil)
                } else {
                    auto.previewState(atHome: true, pausedUntil: nil)
                }
                let view = PanelView(model: m, auto: auto)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .padding(16)
                    .background(dark ? Color(white: 0.08) : Color(white: 0.86))
                render(AnyView(view), dark: dark, to: dir.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
            }
        }
        let hud = HUDView(info: HUDInfo(symbol: "sun.max.fill", text: "70%", fraction: 0.7))
            .background(Color(nsColor: .windowBackgroundColor))
            .clipShape(Capsule())
            .padding(16)
            .background(Color(white: 0.86))
        render(AnyView(hud), dark: false, to: dir.appendingPathComponent("hud-light.png"))

        let settingsModel = model {
            $0.phase = .ready
            $0.isOn = true
            $0.brightness = 62
            $0.ct = 4300
            $0.mode = 1
            $0.scenes[1].name = "写代码"
            $0.scenes[1].brightness = 66
            $0.scenes[1].ct = 5200
        }
        let sheets: [(String, AnyView)] = [
            ("settings-presets", AnyView(PresetSettingsView(model: settingsModel, close: {}))),
        ]
        for (name, view) in sheets {
            let styled = view
                .background(Color(nsColor: .windowBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(16)
                .background(Color(white: 0.86))
            render(AnyView(styled), dark: false, to: dir.appendingPathComponent("\(name)-light.png"))
        }
    }

    private static func render(_ view: AnyView, dark: Bool, to url: URL) {
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 400, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        window.setContentSize(size)
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) { try? data.write(to: url) }
    }

    // MARK: Self-test

    /// Drives the model against the mock helper and checks that changes are coalesced and land.
    static func selfTest() -> Never {
        var failures = 0
        func check(_ ok: Bool, _ what: String) {
            print(ok ? "  ok   \(what)" : "  FAIL \(what)")
            if !ok { failures += 1 }
        }
        func spin(_ t: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(t)) }
        func wait(_ what: String, timeout: TimeInterval = 5, _ cond: () -> Bool) {
            let end = Date().addingTimeInterval(timeout)
            while !cond(), Date() < end { spin(0.02) }
            check(cond(), what)
        }

        // the test must not leave its mock device in the real preferences
        let savedDID = UserDefaults.standard.string(forKey: "selectedDID")
        func finish(_ code: Int32) -> Never {
            UserDefaults.standard.set(savedDID, forKey: "selectedDID")
            UserDefaults.standard.synchronize()
            exit(code)
        }

        let helper = Helper(mock: true)
        let suiteName = "io.github.andyhuo520.lightbar.selftest"
        let suite = UserDefaults(suiteName: suiteName)!
        suite.removePersistentDomain(forName: suiteName)
        let m = LightModel(helper: helper, settingsDefaults: suite)
        m.boot()
        wait("boots to ready") { m.phase == .ready && m.hasState }
        check(m.device?.isBar2 == true, "picked the bar2 device")
        check(m.isOn && m.brightness == 62 && m.ct == 4300 && m.mode == 1, "initial state read")

        // slider drag: 60 rapid values, only the last must stick
        for i in 0..<60 { m.setBrightness(Double(10 + i)); spin(0.005) }
        check(m.brightness == 69, "local value follows the drag")
        spin(2.0)
        var remote: [String: Any] = [:]
        helper.send("state", ["did": "mock-1"]) { if case .success(let a) = $0 { remote = a as? [String: Any] ?? [:] } }
        wait("lamp ends at the last dragged value") { (remote["brightness"] as? Int) == 69 }
        check(m.brightness == 69, "refresh did not snap the slider back")
        check(m.mode == 0, "manual change leaves the preset mode")

        m.setCT(3333)
        check(m.ct == 3350, "colour temperature snaps to 50 K")
        m.setPower(false)
        spin(0.6)
        m.setBrightness(40)
        check(m.isOn, "dragging brightness while off turns the lamp on")
        m.setMode(3)
        m.setDelay(15)
        spin(2.5)
        remote = [:]
        helper.send("state", ["did": "mock-1"]) { if case .success(let a) = $0 { remote = a as? [String: Any] ?? [:] } }
        wait("mode, power and delay landed") {
            (remote["mode"] as? Int) == 3 && (remote["on"] as? Bool) == true
                && (remote["delay"] as? Bool) == true && (remote["delayTime"] as? Int) == 15
        }
        m.setDelay(nil)
        m.setBrightness(40)
        spin(0.9)
        m.hotkeyBrightness(10)
        wait("shortcut glides brightness up by 10") { m.brightness == 50 }
        let ctBefore = m.ct
        m.hotkeyCT(-400)
        wait("shortcut glides the colour temperature warmer") { m.ct == ctBefore - 400 }

        // the shortcut cycles every preset: four lamp modes, then the four scenes
        m.resetCycle()
        check(m.cycleKeys.count == 8, "cycle covers all presets by default")
        m.apply(modePreset: ModePreset.all[0])
        check(m.resolvedPresetKey == "mode:1", "applying a lamp preset marks it active")
        m.cyclePreset()
        check(m.resolvedPresetKey == "mode:2", "shortcut cycles to the next preset")
        m.cyclePreset()
        check(m.resolvedPresetKey == "mode:3", "shortcut keeps cycling")
        m.apply(modePreset: ModePreset.all[3])
        m.cyclePreset()
        check(m.resolvedPresetKey == "scene:focus", "cycle continues from the lamp modes into the scenes")
        m.cyclePreset()
        check(m.resolvedPresetKey == "scene:read", "cycle walks the scene presets")
        m.setCycleEnabled("scene:read", false)
        m.apply(modePreset: ModePreset.all[3])
        m.cyclePreset()
        check(m.resolvedPresetKey == "scene:focus", "an unchecked preset is skipped")
        m.cyclePreset()
        check(m.resolvedPresetKey == "scene:d65", "skipped preset stays out of the loop")
        let reloadedCycle = LightModel(helper: nil, settingsDefaults: suite)
        check(!reloadedCycle.cycleKeys.contains("scene:read") && reloadedCycle.cycleKeys.count == 7,
              "cycle selection persists")
        m.resetCycle()
        check(m.cycleKeys.count == 8, "cycle reset restores every preset")

        // lamp-mode presets fade instead of jumping: the value must pass through the middle
        m.setBrightness(100)
        m.setCT(6500)
        spin(1.0)
        m.apply(modePreset: ModePreset.all[0])
        var midPoints: [Double] = []
        for _ in 0..<12 {
            spin(0.06)
            midPoints.append(m.brightness)
        }
        wait("lamp-mode preset still lands exactly on its values") {
            m.brightness == 50 && m.ct == 2700
        }
        check(midPoints.contains { $0 > 50 && $0 < 100 }, "lamp-mode preset glides through intermediate values")
        check(m.resolvedPresetKey == "mode:1", "lamp-mode highlight survives the mode-0 readback")
        spin(1.2)
        remote = [:]
        helper.send("state", ["did": "mock-1"]) { if case .success(let a) = $0 { remote = a as? [String: Any] ?? [:] } }
        wait("lamp-mode preset lands") {
            (remote["brightness"] as? Int) == 50 && (remote["ct"] as? Int) == 2700
        }
        check(ModePreset.all.map { [Int($0.brightness), Int($0.ct)] } == [[50, 2700], [60, 3500], [50, 4000], [100, 4500]],
              "lamp-mode presets match the lamp's factory defaults")
        m.setBrightness(55)
        check(m.activePresetKey == nil, "manual brightness clears the preset highlight")

        m.apply(scene: LightScene.all[2])
        wait("scene fades to its brightness and colour temperature") {
            m.ct == 6500 && m.brightness == 60
        }
        check(m.isActive(LightScene.all[2]), "scene tile is highlighted")
        var custom = LightScene.all[0]
        custom.name = "写代码"
        custom.ct = 5200
        custom.brightness = 66
        m.scenes[0] = custom
        m.apply(scene: m.scenes[0])
        wait("custom scene fades in") { m.ct == 5200 && m.brightness == 66 }
        check(m.isActive(m.scenes[0]), "custom scene applies")
        let reloadedScenes = LightModel(helper: nil, settingsDefaults: suite)
        check(reloadedScenes.scenes[0].name == "写代码" && reloadedScenes.scenes[0].brightness == 66,
              "custom scene persists")
        m.resetScene(id: "focus")
        check(m.scenes[0] == LightScene.all[0], "scene reset restores the default")
        var manual = 0
        m.onManualLight = { manual += 1 }
        m.setCT(4000, auto: true)
        m.autoPower(true, ct: 3000)
        check(manual == 0 && m.ct == 3000, "automation does not count as a manual change")
        m.setCT(4200)
        check(manual == 1, "a manual colour change is reported")
        func at(_ h: Int, _ min: Int = 0) -> Double {
            Automation.dayCT(at: Calendar.current.date(bySettingHour: h, minute: min, second: 0, of: Date())!)
        }
        check(at(3) == 2700 && at(12) == 5000 && at(23) == 2700, "day curve: warm at night, 5000 K at noon")
        check(at(8) == 4250 && at(17, 30) == 4500 && at(20) == 3600, "day curve: ramps in between")
        check(AmbientCurve.base(lux: 0) == 55 && AmbientCurve.base(lux: 10) == 55, "light curve: moderate in a dark room")
        check(AmbientCurve.base(lux: 100) == 75, "light curve: fills in a dim room")
        check(AmbientCurve.base(lux: 400) == 50 && AmbientCurve.base(lux: 1000) == 25 && AmbientCurve.base(lux: 20000) == 10,
              "light curve: backs off in bright light")
        check((0...40).allSatisfy { i in
            let a = AmbientCurve.base(lux: pow(10, Double(i) / 10)), b = AmbientCurve.base(lux: pow(10, Double(i + 1) / 10))
            return abs(a - b) <= 12
        }, "light curve: no jumps between neighbouring light levels")
        let pref = AmbientCurve.offset(lux: 500, chosen: 60)
        check(AmbientCurve.target(lux: 500, offset: pref) == 60, "a hand-picked brightness is kept at the same room light")
        check(AmbientCurve.target(lux: 2000, offset: pref) < 60 && AmbientCurve.target(lux: 80, offset: pref) > 60,
              "and the lamp still dims in brighter light and fills in dimmer light")
        check(AmbientCurve.target(lux: 5, offset: 90) == 100 && AmbientCurve.target(lux: 5000, offset: -90) == 5, "brightness stays within 5–100")
        var taught = 0
        m.onManualBrightness = { _ in taught += 1 }
        m.setBrightness(33, auto: true)
        m.setBrightness(44)
        check(taught == 1 && m.brightness == 44, "only a manual brightness change teaches the preference")
        var shared = 0
        m.refresh { _ in shared += 1 }
        m.refresh { _ in shared += 1 }
        wait("overlapping reads both complete") { shared == 2 }

        m.logout()
        wait("logout returns to signed-out") { m.phase == .signedOut }
        m.login()
        wait("login shows a QR") { if case .login(let qr) = m.phase { return qr != nil }; return false }
        helper.stop()
        print(failures == 0 ? "SELFTEST PASSED" : "SELFTEST FAILED (\(failures))")
        finish(failures == 0 ? 0 : 1)
    }

    // MARK: Icon

    static func makeIconset(at dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sizes: [(String, Int)] = [
            ("icon_16x16", 16), ("icon_16x16@2x", 32), ("icon_32x32", 32), ("icon_32x32@2x", 64),
            ("icon_128x128", 128), ("icon_128x128@2x", 256), ("icon_256x256", 256), ("icon_256x256@2x", 512),
            ("icon_512x512", 512), ("icon_512x512@2x", 1024),
        ]
        for (name, px) in sizes {
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                                             samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                  let ctx = NSGraphicsContext(bitmapImageRep: rep) else { continue }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            drawIcon(ctx.cgContext, CGFloat(px))
            NSGraphicsContext.restoreGraphicsState()
            if let data = rep.representation(using: .png, properties: [:]) {
                try? data.write(to: dir.appendingPathComponent("\(name).png"))
            }
        }
    }

    /// A light bar on top of a dark monitor, casting a warm cone downwards.
    private static func drawIcon(_ g: CGContext, _ s: CGFloat) {
        let inset = s * 0.1
        let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
        let bg = CGPath(roundedRect: rect, cornerWidth: rect.width * 0.225, cornerHeight: rect.width * 0.225, transform: nil)
        let space = CGColorSpaceCreateDeviceRGB()

        g.saveGState()
        g.addPath(bg)
        g.clip()
        let bgGrad = CGGradient(colorsSpace: space, colors: [
            CGColor(red: 0.16, green: 0.17, blue: 0.21, alpha: 1), CGColor(red: 0.06, green: 0.06, blue: 0.08, alpha: 1),
        ] as CFArray, locations: [0, 1])!
        g.drawLinearGradient(bgGrad, start: CGPoint(x: 0, y: rect.maxY), end: CGPoint(x: 0, y: rect.minY), options: [])

        let barW = rect.width * 0.62, barH = rect.height * 0.085
        let barY = rect.minY + rect.height * 0.66
        let bar = CGRect(x: rect.midX - barW / 2, y: barY, width: barW, height: barH)

        // light cone
        let cone = CGMutablePath()
        cone.move(to: CGPoint(x: bar.minX + barH * 0.3, y: bar.minY))
        cone.addLine(to: CGPoint(x: bar.maxX - barH * 0.3, y: bar.minY))
        cone.addLine(to: CGPoint(x: rect.maxX - rect.width * 0.06, y: rect.minY))
        cone.addLine(to: CGPoint(x: rect.minX + rect.width * 0.06, y: rect.minY))
        cone.closeSubpath()
        g.saveGState()
        g.addPath(cone)
        g.clip()
        let coneGrad = CGGradient(colorsSpace: space, colors: [
            CGColor(red: 1, green: 0.78, blue: 0.36, alpha: 0.85), CGColor(red: 1, green: 0.72, blue: 0.22, alpha: 0.0),
        ] as CFArray, locations: [0, 1])!
        g.drawLinearGradient(coneGrad, start: CGPoint(x: 0, y: bar.minY),
                             end: CGPoint(x: 0, y: rect.minY + rect.height * 0.08), options: [])
        g.restoreGState()

        // bar
        g.addPath(CGPath(roundedRect: bar, cornerWidth: barH / 2, cornerHeight: barH / 2, transform: nil))
        g.setFillColor(CGColor(red: 1, green: 0.95, blue: 0.84, alpha: 1))
        g.setShadow(offset: .zero, blur: s * 0.05, color: CGColor(red: 1, green: 0.75, blue: 0.3, alpha: 0.9))
        g.fillPath()
        g.restoreGState()
    }
}
