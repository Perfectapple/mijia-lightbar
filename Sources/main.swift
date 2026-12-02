import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

let showNotification = Notification.Name((Bundle.main.bundleIdentifier ?? "lightbar") + ".show")

final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// A system-wide shortcut via Carbon, which needs no Accessibility permission.
final class HotKey {
    private var ref: EventHotKeyRef?
    private let id: UInt32
    private static var actions: [UInt32: () -> Void] = [:]
    private static var nextID: UInt32 = 1
    private static var handlerInstalled = false

    init(keyCode: Int, action: @escaping () -> Void) {
        id = HotKey.nextID
        HotKey.nextID += 1
        HotKey.actions[id] = action
        HotKey.installHandler()
        let hkID = EventHotKeyID(signature: OSType(0x4C54_4252), id: id)  // 'LTBR'
        let mods = UInt32(controlKey | optionKey | cmdKey)
        let status = RegisterEventHotKey(UInt32(keyCode), mods, hkID, GetApplicationEventTarget(), 0, &ref)
        if status != noErr { NSLog("Lightbar: could not register shortcut \(keyCode) (\(status))") }
    }

    deinit {
        if let r = ref { UnregisterEventHotKey(r) }
        HotKey.actions[id] = nil
    }

    private static func installHandler() {
        guard !handlerInstalled else { return }
        handlerInstalled = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hk)
            let id = hk.id
            DispatchQueue.main.async { HotKey.actions[id]?() }
            return noErr
        }, 1, &spec, nil, nil)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var helper: Helper!
    private var model: LightModel!
    private var auto: Automation!
    private var panel: KeyPanel!
    private var host: NSHostingController<AnyView>!
    private var hud: NSPanel?
    private var hudHost: NSHostingView<AnyView>?
    private var hudToken = 0
    private var hotkeys: [HotKey] = []
    private var bag = Set<AnyCancellable>()
    private var outsideMonitor: Any?
    private var keyMonitor: Any?
    private var pollTimer: Timer?
    private let mock = CommandLine.arguments.contains("--mock")

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let bid = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: bid).contains(where: { $0 != .current }) {
            DistributedNotificationCenter.default().postNotificationName(showNotification, object: nil,
                                                                         userInfo: nil, deliverImmediately: true)
            exit(0)
        }

        helper = Helper(mock: mock)
        model = LightModel(helper: helper)
        auto = Automation(model: model, live: !mock)

        makeStatusItem()

        let root = PanelView(model: model, auto: auto, quit: { NSApp.terminate(nil) })
            .background(VisualEffect())
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
        host = NSHostingController(rootView: AnyView(root))
        panel = KeyPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentViewController = host
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        model.$isOn.combineLatest(model.$phase).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateStatusIcon() }.store(in: &bag)
        // Resize the panel whenever its content changes height (login, notice, device type).
        model.objectWillChange.receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.fitPanel() }.store(in: &bag)

        model.onHUD = { [weak self] in self?.showHUD($0) }
        model.onHotkeysChanged = { [weak self] in self?.registerHotkeys() }
        model.onNeedsAttention = { [weak self] in self?.showPanel() }
        model.onDockChanged = { [weak self] in self?.applyDockPolicy() }
        applyDockPolicy()
        registerHotkeys()

        DistributedNotificationCenter.default().addObserver(self, selector: #selector(showFromOtherInstance),
                                                            name: showNotification, object: nil)
        auto.objectWillChange.receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.fitPanel() }.store(in: &bag)
        auto.start()
        // "Light on when the computer is opened" needs the app to start with the Mac; keep the two
        // in step unless the user switched start-at-login off themselves.
        if !mock, auto.onWake, !LoginItem.enabled, !LoginItem.declinedByUser { LoginItem.set(true) }
        model.boot()
        if CommandLine.arguments.contains("--show") { showPanel() }
        if CommandLine.arguments.contains("--status-debug") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self = self else { return }
                let f = self.statusItem.button?.window?.frame ?? .zero
                FileHandle.standardError.write("idle \(Int(Automation.idleSeconds()))s heldAwake \(Automation.displayHeldAwake())\n".data(using: .utf8)!)
                FileHandle.standardError.write("ambient \(self.auto.ambient) lux \(self.auto.lux ?? -1) target \(self.auto.ambientTarget ?? -1) brightness \(self.model.brightness)\n".data(using: .utf8)!)
                let line = "status item frame \(f) hidden \(self.statusIconHidden) atHome \(self.auto.atHome) networks \(self.auto.homeNetworks)\n"
                FileHandle.standardError.write(line.data(using: .utf8)!)
            }
        }
    }

    /// The Dock icon is a second way in for when the menu bar has no room for ours.
    private func applyDockPolicy() {
        NSApp.setActivationPolicy(model.showInDock ? .regular : .accessory)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPanel()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        helper?.stop()
    }

    // MARK: Status item

    /// Status items are placed by a saved "preferred position" (distance from the right edge).
    /// New items default to the far left, which on a full menu bar is behind the notch.
    private func makeStatusItem(reset: Bool = false) {
        let name = "LightbarMain"
        let key = "NSStatusItem Preferred Position \(name)"
        if let old = statusItem { NSStatusBar.system.removeStatusItem(old) }
        if reset || UserDefaults.standard.object(forKey: key) == nil {
            UserDefaults.standard.set(10.0, forKey: key)
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.autosaveName = name
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePanel)
        updateStatusIcon()
    }

    private func updateStatusIcon() {
        guard statusItem != nil, model != nil else { return }
        let on = model.phase == .ready && model.isOn
        let names = on ? ["lightbulb.fill"] : ["lightbulb"]
        let img = names.lazy.compactMap { NSImage(systemSymbolName: $0, accessibilityDescription: "Lightbar") }.first
        img?.isTemplate = true
        statusItem.button?.image = img
        statusItem.button?.appearsDisabled = model.phase != .ready
    }

    /// True when the menu bar is too full and the icon was pushed behind the notch or off screen.
    private var statusIconHidden: Bool {
        guard let w = statusItem.button?.window else { return true }
        if !w.occlusionState.contains(.visible) { return true }
        if let screen = w.screen ?? NSScreen.main, let right = screen.auxiliaryTopRightArea {
            return w.frame.minX < right.minX - 1
        }
        return false
    }

    // MARK: Panel

    @objc private func showFromOtherInstance() { showPanel() }

    @objc private func togglePanel() {
        if panel.isVisible { hidePanel() } else { showPanel() }
    }

    private func panelSize() -> NSSize {
        host.view.layoutSubtreeIfNeeded()
        let s = host.view.fittingSize
        return NSSize(width: 300, height: max(s.height, 60))
    }

    private func showPanel() {
        let size = panelSize()
        var origin: NSPoint
        if !statusIconHidden, let bw = statusItem.button?.window, let screen = bw.screen {
            let vf = screen.visibleFrame
            let x = min(max(bw.frame.midX - size.width / 2, vf.minX + 8), vf.maxX - size.width - 8)
            origin = NSPoint(x: x, y: bw.frame.minY - 6 - size.height)
        } else {
            let mouse = NSEvent.mouseLocation
            let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens[0]
            let vf = screen.visibleFrame
            origin = NSPoint(x: vf.maxX - size.width - 12, y: vf.maxY - size.height - 8)
        }
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        panel.makeKeyAndOrderFront(nil)
        panel.invalidateShadow()
        model.refresh()

        if outsideMonitor == nil {
            outsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                self?.hidePanel()
            }
        }
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
                if e.keyCode == UInt16(kVK_Escape) { self?.hidePanel(); return nil }
                return e
            }
        }
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in self?.model.poll() }
    }

    private func hidePanel() {
        panel.orderOut(nil)
        if let m = outsideMonitor { NSEvent.removeMonitor(m); outsideMonitor = nil }
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        pollTimer?.invalidate()
        pollTimer = nil
        if case .login = model.phase { model.cancelLogin() }
    }

    /// Keeps the top edge where it is while the content grows or shrinks.
    private func fitPanel() {
        guard panel.isVisible else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.panel.isVisible else { return }
            let size = self.panelSize()
            let f = self.panel.frame
            guard abs(f.height - size.height) > 0.5 else { return }
            self.panel.setFrame(NSRect(x: f.minX, y: f.maxY - size.height, width: size.width, height: size.height),
                                display: true)
            self.panel.invalidateShadow()
        }
    }

    // MARK: Shortcuts + HUD

    private func registerHotkeys() {
        hotkeys = []
        guard model.hotkeysEnabled else { return }
        hotkeys = [
            HotKey(keyCode: kVK_ANSI_K) { [weak self] in self?.togglePanel() },
            HotKey(keyCode: kVK_ANSI_0) { [weak self] in self?.model.hotkeyToggle() },
            HotKey(keyCode: kVK_ANSI_9) { [weak self] in self?.model.hotkeyToggleDeskMode() },
            HotKey(keyCode: kVK_ANSI_Equal) { [weak self] in self?.model.hotkeyBrightness(10) },
            HotKey(keyCode: kVK_ANSI_Minus) { [weak self] in self?.model.hotkeyBrightness(-10) },
            HotKey(keyCode: kVK_ANSI_RightBracket) { [weak self] in self?.model.hotkeyCT(400) },
            HotKey(keyCode: kVK_ANSI_LeftBracket) { [weak self] in self?.model.hotkeyCT(-400) },
        ]
    }

    private func showHUD(_ info: HUDInfo) {
        if panel.isVisible { return }
        let view = AnyView(HUDView(info: info)
            .background(VisualEffect())
            .clipShape(Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12))))
        if hud == nil {
            let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.level = .statusBar
            p.ignoresMouseEvents = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            let h = NSHostingView(rootView: view)
            p.contentView = h
            hud = p
            hudHost = h
        } else {
            hudHost?.rootView = view
        }
        guard let hud = hud, let hudHost = hudHost else { return }
        let size = hudHost.fittingSize
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens[0]
        let vf = screen.visibleFrame
        hud.setFrame(NSRect(x: vf.midX - size.width / 2, y: vf.maxY - size.height - 14,
                            width: size.width, height: size.height), display: true)
        hud.alphaValue = 1
        hud.orderFrontRegardless()
        hud.invalidateShadow()
        hudToken += 1
        let token = hudToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
            guard let self = self, self.hudToken == token else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.25
                hud.animator().alphaValue = 0
            }, completionHandler: {
                if self.hudToken == token { hud.orderOut(nil) }
            })
        }
    }
}

// MARK: - Entry point

let args = CommandLine.arguments
if let i = args.firstIndex(of: "--render-preview"), i + 1 < args.count {
    _ = NSApplication.shared
    DevTools.renderPreviews(to: URL(fileURLWithPath: args[i + 1]))
    exit(0)
}
if let i = args.firstIndex(of: "--login-item"), i + 1 < args.count {
    if args[i + 1] == "on" { LoginItem.set(true) }
    if args[i + 1] == "off" { LoginItem.set(false) }
    print("login item enabled:", LoginItem.enabled)
    exit(0)
}
if args.contains("--selftest") {
    _ = NSApplication.shared
    DevTools.selfTest()
}
if let i = args.firstIndex(of: "--make-icon"), i + 1 < args.count {
    DevTools.makeIconset(at: URL(fileURLWithPath: args[i + 1]))
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
