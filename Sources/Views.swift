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

/// Control Center style slider: a tall rounded track with a round thumb.
struct TrackSlider: View {
    enum Style { case fill(Color), gradient([Color]) }

    let value: Double
    let range: ClosedRange<Double>
    let style: Style
    let onChange: (Double) -> Void

    private let height: CGFloat = 24

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let frac = CGFloat((value - range.lowerBound) / (range.upperBound - range.lowerBound))
            let x = height / 2 + (w - height) * min(max(frac, 0), 1)
            ZStack(alignment: .leading) {
                switch style {
                case .fill(let color):
                    Capsule().fill(Color.primary.opacity(0.10))
                    Capsule().fill(color).frame(width: x + height / 2)
                case .gradient(let colors):
                    Capsule().fill(LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing))
                }
                Circle()
                    .fill(Color.white)
                    .shadow(color: .black.opacity(0.28), radius: 2, y: 0.5)
                    .overlay(Circle().strokeBorder(Color.black.opacity(0.06)))
                    .frame(width: height - 3, height: height - 3)
                    .offset(x: x - (height - 3) / 2)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                let f = Double(min(max((g.location.x - height / 2) / (w - height), 0), 1))
                onChange(range.lowerBound + f * (range.upperBound - range.lowerBound))
            })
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
        if let m = LightMode.name(model.activeModePreset ?? model.mode) { return "已开启 · \(m)模式" }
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
                TrackSlider(value: model.brightness, range: LightModel.brightnessRange,
                            style: .fill(Palette.amber)) { model.setBrightness($0) }
            }

            VStack(alignment: .leading, spacing: 6) {
                row("thermometer.medium", "色温", "\(Int(model.ct))K",
                    minus: { model.setCT(model.ct - 50) },
                    plus: { model.setCT(model.ct + 50) })
                TrackSlider(value: model.ct, range: LightModel.ctRange,
                            style: .gradient([Palette.warm, Palette.neutral, Palette.cool])) { model.setCT($0) }
                HStack(spacing: 4) {
                    ForEach(CTPreset.all, id: \.self) { k in
                        let selected = model.isOn && model.ct == k
                        Button { model.setCT(k) } label: {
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
                    ForEach(model.modePresets) { mp in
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
                    Text("9　\(model.toggleModeAName) / \(model.toggleModeBName) 切换")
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
                    model.resetToggleModes()
                    model.resetModePresets()
                    model.resetScenes()
                }
                .font(.caption)
            }
            Text("灯内预设会同时设置模式、亮度和色温；修改立即保存。")
                .font(.caption)
                .foregroundStyle(.secondary)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        sectionTitle("9 键切换的模式")
                        Picker("第一个模式", selection: Binding(get: { model.toggleModeA },
                                                               set: { model.setToggleModeA($0) })) {
                            ForEach(LightMode.all, id: \.id) { m in
                                Label(m.name, systemImage: m.symbol).tag(m.id)
                            }
                        }
                        Picker("第二个模式", selection: Binding(get: { model.toggleModeB },
                                                               set: { model.setToggleModeB($0) })) {
                            ForEach(LightMode.all, id: \.id) { m in
                                Label(m.name, systemImage: m.symbol).tag(m.id)
                            }
                        }
                        Text("当前：\(model.toggleModeAName) ↔ \(model.toggleModeBName)")
                            .font(.caption).foregroundStyle(.secondary)
                        Button("恢复默认（电脑 ↔ 办公）") { model.resetToggleModes() }
                            .buttonStyle(.link).font(.caption)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        sectionTitle("灯内预设")
                        ForEach($model.modePresets) { $mp in
                            modeRow($mp)
                        }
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
        .frame(width: 400, height: 600)
        .onDisappear {
            model.normalizeModePresets()
            model.normalizeScenes()
        }
    }

    private func modeRow(_ mp: Binding<ModePreset>) -> some View {
        let info = LightMode.all.first { $0.id == mp.wrappedValue.id }
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Image(systemName: info?.symbol ?? "lightbulb")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                Text(info?.name ?? "模式").font(.callout)
                Spacer()
                Button("重置") { model.resetModePreset(id: mp.wrappedValue.id) }
                    .font(.caption)
                    .buttonStyle(.link)
            }
            sliderRow("亮度", value: mp.wrappedValue.brightness, range: LightModel.brightnessRange,
                      style: .fill(Palette.amber), suffix: "%", step: 1) {
                mp.wrappedValue.brightness = $0
            }
            sliderRow("色温", value: mp.wrappedValue.ct, range: LightModel.ctRange,
                      style: .gradient([Palette.warm, Palette.neutral, Palette.cool]), suffix: "K", step: 50) {
                mp.wrappedValue.ct = $0
            }
        }
        .padding(7)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.05)))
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
            sliderRow("亮度", value: scene.wrappedValue.brightness, range: LightModel.brightnessRange,
                      style: .fill(Palette.amber), suffix: "%", step: 1) {
                scene.wrappedValue.brightness = $0
            }
            sliderRow("色温", value: scene.wrappedValue.ct, range: LightModel.ctRange,
                      style: .gradient([Palette.warm, Palette.neutral, Palette.cool]), suffix: "K", step: 50) {
                scene.wrappedValue.ct = $0
            }
        }
        .padding(7)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.05)))
    }

    /// Custom track slider: same look as the main panel, without the system tick marks.
    private func sliderRow(_ label: String, value: Double, range: ClosedRange<Double>,
                           style: TrackSlider.Style, suffix: String, step: Double,
                           onChange: @escaping (Double) -> Void) -> some View {
        HStack(spacing: 8) {
            Text(label).font(.caption).foregroundStyle(.secondary).frame(width: 30, alignment: .leading)
            TrackSlider(value: value, range: range, style: style) {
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
