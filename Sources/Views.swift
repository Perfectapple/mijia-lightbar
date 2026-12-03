import AppKit
import CoreImage
import ServiceManagement
import SwiftUI

enum Palette {
    static let amber = Color(red: 1.0, green: 0.72, blue: 0.22)
    static let warm = Color(red: 1.0, green: 0.66, blue: 0.34)
    static let neutral = Color(red: 1.0, green: 0.93, blue: 0.84)
    static let cool = Color(red: 0.74, green: 0.86, blue: 1.0)
}

struct VisualEffect: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .popover
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// Per-slider interaction state. Bare swiftc cannot expand SwiftUI macros (@State),
/// so state lives in stable ObservableObject instances keyed by slider identity.
final class SliderUI: ObservableObject {
    @Published var hovering = false
    @Published var active = false
    /// True only while the pointer actually moves; a plain click keeps false so the
    /// fill/thumb spring to the clicked value (Apple Control Center behavior).
    @Published var dragging = false
}

enum SliderUIStore {
    private static var map: [String: SliderUI] = [:]
    static func ui(_ key: String) -> SliderUI {
        if let u = map[key] { return u }
        let u = SliderUI()
        map[key] = u
        return u
    }
}

/// Pixel-matched replica of the macOS Control Center brightness/volume slider
/// (measured on macOS 27): 4pt track, white fill, NO thumb at rest; a white rounded
/// thumb springs in on hover; while pressed it grows into a larger outlined bubble
/// with a transparent interior; releasing springs back. Track thickness never changes.
/// Apple ships this only as private SwiftUI views inside system extensions
/// (Sound.appex / DisplaysExt.appex), so there is no public or linkable API to call.
struct TrackSlider: View {
    enum Style { case plain, gradient([Color]) }

    let value: Double
    let range: ClosedRange<Double>
    let style: Style
    @ObservedObject var ui: SliderUI
    let onChange: (Double) -> Void

    private let track: CGFloat = 4
    private let height: CGFloat = 22
    private let hoverSize = CGSize(width: 17, height: 15)
    private let pressSize = CGSize(width: 23, height: 19)

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let frac = min(max(CGFloat((value - range.lowerBound) / (range.upperBound - range.lowerBound)), 0), 1)
            let x = frac * w
            let knobW = ui.active ? pressSize.width : hoverSize.width
            let knobH = ui.active ? pressSize.height : hoverSize.height
            let cx = min(max(x, knobW / 2), w - knobW / 2)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.22))
                    .frame(height: track)
                switch style {
                case .plain:
                    Capsule()
                        .fill(Color.white)
                        .frame(width: max(x, track), height: track)
                case .gradient(let colors):
                    Capsule()
                        .fill(LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing))
                        .frame(height: track)
                }
                RoundedRectangle(cornerRadius: knobH / 2 - 1, style: .continuous)
                    .fill(ui.active ? Color.white.opacity(0.06) : Color.white)
                    .overlay(
                        RoundedRectangle(cornerRadius: knobH / 2 - 1, style: .continuous)
                            .strokeBorder(Color.primary.opacity(ui.active ? 0.45 : 0), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(ui.active ? 0.10 : (ui.hovering ? 0.18 : 0)), radius: 2, y: 0.5)
                    .frame(width: knobW, height: knobH)
                    .opacity(ui.hovering || ui.active ? 1 : 0)
                    .scaleEffect(ui.hovering || ui.active ? 1 : 0.5)
                    .offset(x: cx - knobW / 2)
            }
            .frame(height: height)
            .contentShape(Rectangle())
            .onHover { h in
                withAnimation(.spring(response: 0.30, dampingFraction: 0.72)) { ui.hovering = h }
            }
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in
                    if !ui.active {
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.72)) { ui.active = true }
                    }
                    if abs(g.translation.width) > 2 || abs(g.translation.height) > 2 { ui.dragging = true }
                    let f = Double(min(max(g.location.x / w, 0), 1))
                    onChange(range.lowerBound + f * (range.upperBound - range.lowerBound))
                }
                .onEnded { _ in
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.68)) { ui.active = false }
                    ui.dragging = false
                })
            // Public Apple spring engine (same physics as CASpringAnimation / Control Center):
            // clicks and external value changes glide over with a spring; live drags track 1:1.
            .animation(ui.dragging ? nil : .spring(response: 0.38, dampingFraction: 0.86), value: frac)
        }
        .frame(height: height)
    }
}

struct PanelView: View {
    @ObservedObject var model: LightModel
    @ObservedObject var auto: Automation
    var quit: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch model.phase {
            case .starting:
                centered {
                    ProgressView().controlSize(.small)
                    Text("正在连接米家…").font(.callout).foregroundStyle(.secondary)
                }
            case .signedOut:
                signedOut
            case .login(let qr):
                login(qr)
            case .ready:
                controls
            case .failed(let msg):
                centered {
                    Image(systemName: "exclamationmark.triangle").font(.title2).foregroundStyle(.orange)
                    Text(msg).font(.callout).multilineTextAlignment(.center).foregroundStyle(.secondary)
                    Button("重试") { model.retry() }
                }
            }
            if let notice = model.notice {
                Label(notice, systemImage: "exclamationmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider().opacity(0.6)
            footer
        }
        .frame(width: 300)
        .sheet(item: $model.settingsPage) { page in
            PresetSettingsView(model: model) { model.settingsPage = nil }
        }
    }

    private func centered<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        VStack(spacing: 10, content: content)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 20)
            .padding(.vertical, 26)
    }

    // MARK: Signed out / login

    private var signedOut: some View {
        centered {
            Image(systemName: "lightbulb.fill")
                .font(.system(size: 30))
                .foregroundStyle(Palette.amber)
            Text("登录米家账号").font(.headline)
            Text("用米家 App 扫一次码，之后就能在这里直接调显示器挂灯。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button("扫码登录") { model.login() }
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
        }
    }

    private func login(_ qr: String?) -> some View {
        centered {
            Text("用米家 App 扫码").font(.headline)
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white)
                if let qr = qr, let img = QRCode.image(qr) {
                    Image(nsImage: img)
                        .interpolation(.none)
                        .resizable()
                        .padding(10)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(width: 196, height: 196)
            Text("米家 App 首页右上角「＋」→「扫一扫」，在手机上确认登录。二维码约 2 分钟后自动更新。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button("取消") { model.cancelLogin() }
        }
    }

    // MARK: Controls

    private var subtitle: String {
        guard let dev = model.device else { return "" }
        if !dev.online { return "设备离线" }
        if !model.hasState { return "读取中…" }
        if !model.isOn { return "已关闭" }
        if let k = model.resolvedPresetKey { return "已开启 · \(model.presetName(k))" }
        return "已开启"
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 10) {
                ZStack {
                    Circle().fill(model.isOn ? Palette.amber : Color.primary.opacity(0.10))
                    Image(systemName: "lightbulb.fill")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(model.isOn ? Color.black.opacity(0.75) : Color.secondary)
                }
                .frame(width: 34, height: 34)
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.device?.name ?? "显示器挂灯").font(.headline).lineLimit(1)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Toggle("", isOn: Binding(get: { model.isOn }, set: { model.setPower($0) }))
                    .toggleStyle(.switch)
                    .labelsHidden()
            }

            VStack(alignment: .leading, spacing: 6) {
                row("sun.max.fill", "亮度", "\(Int(model.brightness))%",
                    minus: { model.setBrightness(model.brightness - 1) },
                    plus: { model.setBrightness(model.brightness + 1) })
                HStack(spacing: 8) {
                    Image(systemName: "sun.min").font(.system(size: 10)).foregroundStyle(.secondary)
                    TrackSlider(value: model.brightness, range: LightModel.brightnessRange,
                                style: .plain, ui: SliderUIStore.ui("panel.b")) { model.setBrightness($0) }
                    Image(systemName: "sun.max.fill").font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                row("thermometer.medium", "色温", "\(Int(model.ct))K",
                    minus: { model.setCT(model.ct - 50) },
                    plus: { model.setCT(model.ct + 50) })
                HStack(spacing: 8) {
                    Image(systemName: "flame.fill").font(.system(size: 10)).foregroundStyle(Palette.warm)
                    TrackSlider(value: model.ct, range: LightModel.ctRange,
                                style: .plain, ui: SliderUIStore.ui("panel.c")) { model.setCT($0) }
                    Image(systemName: "snowflake").font(.system(size: 11)).foregroundStyle(Palette.cool)
                }
                HStack(spacing: 4) {
                    ForEach(CTPreset.all, id: \.self) { k in
                        let selected = model.isOn && model.ct == k
                        Button { model.setCT(k, animated: true) } label: {
                            Text(verbatim: "\(Int(k))")
                                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 4)
                                .background(Capsule().fill(selected ? Palette.amber : Color.primary.opacity(0.08)))
                                .foregroundStyle(selected ? Color.black.opacity(0.8) : Color.primary)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 2)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    sectionTitle("预设")
                    Spacer()
                    Button { model.settingsPage = .presets } label: {
                        Image(systemName: "slider.horizontal.3").font(.caption)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("编辑预设")
                }
                HStack(spacing: 6) {
                    ForEach(ModePreset.all) { mp in
                        let info = LightMode.all.first { $0.id == mp.id }
                        tile(info?.symbol ?? "lightbulb", info?.name ?? "模式",
                             detail: "\(Int(mp.ct))K·\(Int(mp.brightness))%",
                             selected: model.isActive(modePreset: mp)) { model.apply(modePreset: mp) }
                    }
                }
                HStack(spacing: 6) {
                    ForEach(model.scenes) { sc in
                        tile(sc.symbol, sc.name, detail: "\(Int(sc.ct))K·\(Int(sc.brightness))%",
                             selected: model.isActive(sc)) { model.apply(scene: sc) }
                    }
                }
            }

            if model.device?.isBar2 == true {
                HStack {
                    Label("延时关灯", systemImage: "timer").font(.callout)
                    Spacer()
                    Menu {
                        ForEach([5, 10, 15, 30, 60], id: \.self) { m in
                            Button("\(m) 分钟后关灯") { model.setDelay(m) }
                        }
                        if model.delayOn {
                            Divider()
                            Button("取消延时") { model.setDelay(nil) }
                        }
                    } label: {
                        Text(model.delayOn ? "剩 \(max(model.delayRemain, 1)) 分钟" : "关闭")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }

            Divider().opacity(0.6)
            automation
        }
        .padding(14)
    }

    private var automation: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("自动化")
            HStack {
                Label("打开电脑时开灯", systemImage: "power").font(.callout)
                Spacer()
                miniSwitch($auto.onWake)
            }
            HStack {
                Label("离开时关灯", systemImage: "figure.walk").font(.callout)
                Spacer()
                Menu {
                    ForEach(Automation.idleChoices, id: \.self) { m in
                        Button("\(m) 分钟无操作") { auto.idleMinutes = m }
                    }
                } label: {
                    Text(verbatim: "\(auto.idleMinutes) 分钟").font(.caption)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(!auto.offAway)
                miniSwitch($auto.offAway)
            }
            HStack {
                Label("节律色温", systemImage: "sun.horizon").font(.callout)
                Spacer()
                if auto.circadian {
                    Text(verbatim: auto.circadianPaused ? "暂停中" : "此刻 \(Int(auto.dayTarget))K")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                miniSwitch($auto.circadian)
            }
            HStack {
                Label("光感亮度", systemImage: "sensor").font(.callout)
                Spacer()
                if auto.ambient {
                    Text(verbatim: auto.lux.map { "环境 \(Int($0)) lux" } ?? "读不到光感")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(auto.ambientUnavailable ? .orange : .secondary)
                }
                miniSwitch($auto.ambient)
            }
            if auto.ambient, auto.ambientUnavailable {
                Text("合上盖子，或这台 Mac 没有环境光传感器时，光感亮度不工作。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if auto.circadian, auto.circadianPaused, let until = auto.pausedUntil {
                HStack(spacing: 6) {
                    Text("你手动调过色温，节律暂停到 \(until.formatted(date: .omitted, time: .shortened))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("恢复") { auto.resumeCircadian() }.buttonStyle(.link).font(.caption)
                }
            }
            if auto.enabled, auto.onlyHomeNetwork, !auto.atHome {
                HStack(spacing: 6) {
                    Label("不在挂灯所在的网络，自动化已暂停", systemImage: "wifi.exclamationmark")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("设为这里") { auto.rememberCurrentNetwork() }.buttonStyle(.link).font(.caption)
                }
            }
        }
    }

    private func miniSwitch(_ binding: Binding<Bool>) -> some View {
        Toggle("", isOn: binding).toggleStyle(.switch).controlSize(.mini).labelsHidden()
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
    }

    private func tile(_ symbol: String, _ name: String, detail: String?, selected: Bool,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: symbol).font(.system(size: 14)).frame(height: 17)
                Text(name).font(.caption).lineLimit(1).minimumScaleFactor(0.75)
                if let detail = detail {
                    Text(detail)
                        .font(.system(size: 8.5).monospacedDigit())
                        .opacity(0.65)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(selected ? Palette.amber : Color.primary.opacity(0.08)))
            .foregroundStyle(selected ? Color.black.opacity(0.8) : Color.primary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func row(_ symbol: String, _ title: String, _ value: String,
                     minus: @escaping () -> Void, plus: @escaping () -> Void) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).font(.caption).foregroundStyle(.secondary).frame(width: 14)
            Text(title).font(.callout)
            Spacer()
            stepButton("minus", minus)
            Text(value).font(.callout.monospacedDigit()).foregroundStyle(.secondary).frame(minWidth: 50)
            stepButton("plus", plus)
        }
    }

    private func stepButton(_ symbol: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .bold))
                .frame(width: 18, height: 18)
                .background(Circle().fill(Color.primary.opacity(0.08)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 8) {
            if model.devices.count > 1 {
                Menu {
                    ForEach(model.devices) { d in
                        Button {
                            model.select(d.did)
                        } label: {
                            if d.did == model.selectedDID { Label(d.name, systemImage: "checkmark") } else { Text(d.name) }
                        }
                    }
                } label: {
                    Text("切换灯具").font(.caption)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            } else {
                Text("Lightbar").font(.caption).foregroundStyle(.tertiary)
            }
            Spacer()
            Menu {
                Toggle("启用全局快捷键", isOn: $model.hotkeysEnabled)
                Section("快捷键（⌃⌥⌘ +）") {
                    Text("K　打开面板")
                    Text("0　开关灯")
                    Text("9　切换预设")
                    Text("=  /  -　亮度增减")
                    Text("]  /  [　色温冷暖")
                    Divider()
                    Button("编辑预设…") { model.settingsPage = .presets }
                }
                Divider()
                Toggle("登录时启动", isOn: Binding(get: { LoginItem.enabled }, set: { LoginItem.set($0, byUser: true) }))
                Toggle("在程序坞显示图标", isOn: $model.showInDock)
                Divider()
                Toggle("只在挂灯所在的网络自动执行", isOn: $auto.onlyHomeNetwork)
                Button("把当前网络设为挂灯所在的网络") { auto.rememberCurrentNetwork() }
                if model.phase == .ready {
                    Button("退出米家登录") { model.logout() }
                }
                Divider()
                Button("退出 Lightbar") { quit() }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }
}

// MARK: Settings sheets

struct PresetSettingsView: View {
    @ObservedObject var model: LightModel
    var close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("预设").font(.headline)
                Spacer()
                Button("全部恢复默认") {
                    model.resetCycle()
                    model.resetScenes()
                }
                .font(.caption)
            }
            Text("场景预设的名称、亮度和色温会立即保存。")
                .font(.caption)
                .foregroundStyle(.secondary)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        sectionTitle("模式切换")
                        Text("按 ⌃⌥⌘9 依次切换到下一个勾选的预设。")
                            .font(.caption).foregroundStyle(.secondary)
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 8),
                                            GridItem(.flexible(), spacing: 8)], spacing: 6) {
                            ForEach(model.cycleEntries) { entry in
                                let on = model.cycleKeys.contains(entry.key)
                                Button { model.setCycleEnabled(entry.key, !on) } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: entry.symbol).font(.system(size: 10.5))
                                        Text(entry.name).font(.caption).lineLimit(1)
                                        Spacer(minLength: 2)
                                        Image(systemName: on ? "checkmark.circle.fill" : "circle")
                                            .font(.system(size: 10))
                                            .opacity(on ? 1 : 0.45)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .frame(maxWidth: .infinity)
                                    .background(Capsule().fill(on ? Palette.amber : Color.primary.opacity(0.08)))
                                    .foregroundStyle(on ? Color.black.opacity(0.8) : Color.primary)
                                    .contentShape(Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        Button("恢复默认（全部预设）") { model.resetCycle() }
                            .buttonStyle(.link).font(.caption)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        sectionTitle("场景预设")
                        ForEach($model.scenes) { $scene in
                            sceneRow($scene)
                        }
                    }
                }
                .padding(.vertical, 2)
            }

            Divider()
            HStack {
                Spacer()
                Button("完成") { close() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 400, height: 560)
        .onDisappear { model.normalizeScenes() }
    }

    private func sceneRow(_ scene: Binding<LightScene>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Image(systemName: scene.wrappedValue.symbol)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                TextField("名称", text: scene.name)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(width: 86)
                Spacer()
                Button("重置") { model.resetScene(id: scene.wrappedValue.id) }
                    .font(.caption)
                    .buttonStyle(.link)
            }
            sliderRow("亮度", key: "scene.\(scene.wrappedValue.id).b", value: scene.wrappedValue.brightness, range: LightModel.brightnessRange,
                      style: .plain, suffix: "%", step: 1) {
                scene.wrappedValue.brightness = $0
            }
            sliderRow("色温", key: "scene.\(scene.wrappedValue.id).c", value: scene.wrappedValue.ct, range: LightModel.ctRange,
                      style: .plain, suffix: "K", step: 50) {
                scene.wrappedValue.ct = $0
            }
        }
        .padding(7)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.05)))
    }

    /// Custom track slider: same look as the main panel, without the system tick marks.
    private func sliderRow(_ label: String, key: String, value: Double, range: ClosedRange<Double>,
                           style: TrackSlider.Style, suffix: String, step: Double,
                           onChange: @escaping (Double) -> Void) -> some View {
        HStack(spacing: 8) {
            Text(label).font(.caption).foregroundStyle(.secondary).frame(width: 30, alignment: .leading)
            TrackSlider(value: value, range: range, style: style, ui: SliderUIStore.ui(key)) {
                onChange(($0 / step).rounded() * step)
            }
            Text(verbatim: "\(Int(value))\(suffix)")
                .font(.caption.monospacedDigit()).frame(width: 46, alignment: .trailing)
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
    }
}

struct HUDView: View {
    let info: HUDInfo

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: info.symbol).font(.system(size: 16, weight: .medium)).frame(width: 22)
            if let f = info.fraction {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.15))
                        Capsule().fill(Palette.amber).frame(width: max(6, geo.size.width * CGFloat(min(max(f, 0), 1))))
                    }
                }
                .frame(width: 120, height: 6)
            }
            Text(info.text).font(.system(size: 14, weight: .medium).monospacedDigit())
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
        .fixedSize()
    }
}

enum QRCode {
    static func image(_ text: String) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let out = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cg = CIContext().createCGImage(out, from: out.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}

enum LoginItem {
    static var enabled: Bool { SMAppService.mainApp.status == .enabled }
    /// True once the user has switched start-at-login off by hand; automation then leaves it alone.
    static var declinedByUser: Bool { UserDefaults.standard.bool(forKey: "loginItem.declined") }

    static func set(_ on: Bool, byUser: Bool = false) {
        if byUser { UserDefaults.standard.set(!on, forKey: "loginItem.declined") }
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("Lightbar: login item change failed: \(error)")
        }
    }
}
