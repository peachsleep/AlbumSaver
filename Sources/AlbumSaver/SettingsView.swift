import SwiftUI
import AppKit
import ServiceManagement
import UniformTypeIdentifiers

struct SettingsView: View {
    @ObservedObject var display: DisplayController
    @ObservedObject var wall: WallModel
    @ObservedObject var router: SettingsRouter
    @State private var loginItem = SMAppService.mainApp.status == .enabled
    @State private var loginNote = ""
    @AppStorage(LyricsSettings.allowUnofficialKey) private var allowUnofficialLyrics = false
    @AppStorage(Appearance.wallBrightnessKey) private var wallBrightness = Appearance.defaultWallBrightness
    @AppStorage(Appearance.musicBrightnessKey) private var musicBrightness = Appearance.defaultMusicBrightness
    @ObservedObject private var platformSettings = PlatformSettings.shared
    @ObservedObject private var wallSettings = WallSettings.shared
    @State private var pendingWallRefresh = false
    @State private var orderCheckTask: Task<Void, Never>?
    @State private var accessibilityTrusted = QQMusicMenuControl.isTrusted

    var body: some View {
        ScrollViewReader { proxy in
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
            Text("设置").font(.system(size: 17, weight: .bold))

            GroupBox("运行方式") {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("开机自动运行(不用手动打开 App,播放音乐就自动显示)", isOn: Binding(get: { loginItem }, set: { on in
                        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }; loginNote = "" }
                        catch { loginNote = "设置失败: \(error.localizedDescription)" }
                        loginItem = SMAppService.mainApp.status == .enabled
                        if on && !loginItem { loginNote = loginNote.isEmpty ? "需要在 系统设置 → 通用 → 登录项 里允许 AlbumSaver" : loginNote }
                    }))
                    if !loginNote.isEmpty { Text(loginNote).font(.caption).foregroundStyle(.orange) }
                    Toggle("启动时打开这个主窗口(关掉则静默后台运行)", isOn: display.$openMainOnLaunch)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
            }.tourSection(router, "run")

            GroupBox("音乐平台") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("支持 Apple Music、QQ音乐、网易云音乐。哪个平台开始播放就显示哪个；多个平台同时在播放时优先显示最近开始播放的平台，之后按下面顺序选。拖动调整顺序，越靠上优先级越高。")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    PlatformOrderEditor(settings: platformSettings)
                    HStack(alignment: .top, spacing: 8) {
                        Text(accessibilityTrusted
                             ? "已允许辅助功能权限：即使 Bilibili、浏览器等其他应用占用了系统媒体控制，也能准确控制 QQ音乐。"
                             : "当 Bilibili、浏览器等其他应用占用了系统媒体控制时，要准确控制 QQ音乐 需要开启「辅助功能」权限。")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if !accessibilityTrusted {
                            Button("去开启") {
                                _ = QQMusicMenuControl.requestTrustPrompt()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                                    QQMusicMenuControl.openAccessibilitySettings()
                                }
                            }.controlSize(.small)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
            }.tourSection(router, "platform")

            GroupBox("专辑墙") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("选择优先从哪个音乐平台取专辑封面，拖动调整顺序，越靠上优先级越高。QQ音乐、网易云音乐会读取本机的歌单与最近播放记录，记录不足或抓不到时自动用榜单补足（未登录也能用榜单）；你自己导入的图片始终最优先，全部来源不足时也会自动用榜单兜底。只有一个音乐平台在线时会把它的封面提到最前，多个平台同时在线时以这里的顺序为准。")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    WallSourceOrderEditor(settings: wallSettings)
                    Text("切换或刷新专辑墙可能需要等待 1–3 分钟，请耐心等待～")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if wall.loading || wall.refreshing {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在刷新专辑墙，可能需要 1–3 分钟，请耐心等待…")
                                .font(.caption).foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
            }.tourSection(router, "wall")

            VStack(alignment: .leading, spacing: 14) {
            GroupBox("播放时") {
                Picker("", selection: Binding(get: { display.mode }, set: { display.modeRaw = $0.rawValue; display.modeChanged() })) {
                    ForEach(DisplayMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.radioGroup).labelsHidden().frame(maxWidth: .infinity, alignment: .leading).padding(6)
            }

            GroupBox("亮度") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("当作壁纸时的专辑墙")
                        Spacer()
                        Text("\(Int(wallBrightness))%").monospacedDigit().foregroundStyle(.secondary)
                    }
                    Slider(value: $wallBrightness, in: 15...100, step: 1)
                    HStack {
                        Text("音乐播放画面")
                        Spacer()
                        Text("\(Int(musicBrightness))%").monospacedDigit().foregroundStyle(.secondary)
                    }
                    Slider(value: $musicBrightness, in: 15...100, step: 1)
                    Text("调整整体明暗；桌面层的顶部、底部渐变仍会保留。")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
            }
            }.tourSection(router, "playmode")

            GroupBox("屏保与菜单栏") {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("空闲时自动全屏", isOn: display.$autoSaver)
                    Picker("空闲时间", selection: display.$idleMinutes) {
                        ForEach([1, 2, 5, 10, 15, 30], id: \.self) { Text("\($0) 分钟").tag($0) }
                    }.frame(width: 220)
                    Toggle("锁屏时还原原壁纸(锁屏界面用的就是桌面壁纸)", isOn: display.$restoreOnLock)
                    Toggle("桌面层时替换壁纸,让菜单栏变深色(关闭后还原壁纸)", isOn: Binding(get: { display.tintMenuBar }, set: { display.tintMenuBar = $0; display.syncTint() }))
                }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
            }

            GroupBox("歌词") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("部分歌词可能无法很快地显示，这是因为歌词需要联网获取，有些歌曲需要多等一会儿，或者暂时找不到对应的歌词。\n\n打开下面这个开关，能够让更多歌曲更快地获得歌词；不打开也不影响使用，只是部分歌曲可能会有歌词不显示的情况。")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Toggle("允许使用非官方歌词源（网易云）", isOn: $allowUnofficialLyrics)
                    Text("开启后会向 music.163.com 查询歌名和歌手名，不会发送账号信息。")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
            }.tourSection(router, "lyrics")

            HStack {
                Button("立即全屏") { display.showOverlayNow() }
                Button("导入图片…") { wall.pickImagesAndImport() }
                Button("刷新封面墙") {
                    wall.reload()
                }.disabled(wall.loading || wall.refreshing)
                Button("使用引导") { Core.shared.showOnboarding() }
                    .disabled(Core.shared.tour.isActive)
            }
            }
            .padding(20)
            .frame(width: 460, alignment: .leading)
        }
        .frame(width: 460, height: 640)
        .onAppear {
            if let target = router.scrollTarget {
                DispatchQueue.main.async { scroll(proxy, to: target, animated: false) }
            }
        }
        .onChange(of: router.scrollTarget) { _, target in
            guard let target else { return }
            scroll(proxy, to: target)
        }
        }
        .frame(width: 460, height: 640)
        .alert("刷新专辑墙？", isPresented: $pendingWallRefresh) {
            Button("刷新封面墙") { wall.reload() }
            Button("暂不刷新", role: .cancel) {}
        } message: {
            Text("调整后的来源顺序会影响当前正在显示的专辑墙，是否立即按新顺序刷新？刷新可能需要等待 1–3 分钟，期间设置页的“专辑墙”一栏会持续显示正在刷新。")
        }
        .onChange(of: wallSettings.platformOrder) { _, newOrder in
            // 拖动过程中会连续改顺序，停下来后再判断一次；只在实际影响当前专辑墙时提示
            orderCheckTask?.cancel()
            orderCheckTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 450_000_000)
                guard !Task.isCancelled else { return }
                let active = Core.shared.model.music.activePlatform
                let effective = WallSettings.effectiveOrder(platformOrder: newOrder,
                                                            activePlatform: active,
                                                           running: WallSettings.runningPlatforms())
                if wall.wouldChangeDisplay(with: effective) {
                    pendingWallRefresh = true
                }
            }
        }
        .onDisappear { orderCheckTask?.cancel() }
        .onAppear { accessibilityTrusted = QQMusicMenuControl.isTrusted }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            accessibilityTrusted = QQMusicMenuControl.isTrusted
        }
    }

    private func scroll(_ proxy: ScrollViewProxy, to target: String, animated: Bool = true) {
        let anchor: UnitPoint
        switch target {
        case "lyrics": anchor = .bottom
        case "run": anchor = .top
        default: anchor = .center
        }
        let action = { proxy.scrollTo(target, anchor: anchor) }
        if animated { withAnimation(.easeInOut(duration: 0.3)) { action() } } else { action() }
    }
}

/// 引导时给对应设置板块加一圈高亮描边
extension View {
    func tourSection(_ router: SettingsRouter, _ id: String) -> some View {
        self
            .id(id)
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(Color(red: 0.42, green: 0.35, blue: 0.90), lineWidth: 2.4)
                    .padding(-2)
                    .opacity(router.highlight == id ? 1 : 0)
                    .allowsHitTesting(false)
            )
            .animation(.easeInOut(duration: 0.22), value: router.highlight)
    }
}

/// 主窗口右上角的齿轮, 点击弹出设置
struct SettingsButton: View {
    @ObservedObject var display: DisplayController
    @ObservedObject var wall: WallModel
    @ObservedObject var router: SettingsRouter
    @State private var hover = false
    var body: some View {
        Button { router.isPresented.toggle() } label: {
            Image(systemName: "gearshape.fill").font(.system(size: 16)).foregroundStyle(.white)
                .padding(10).background(Circle().fill(.black.opacity(hover ? 0.5 : 0.25)))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .opacity(hover || router.isPresented ? 1 : 0.5)
        .animation(.easeOut(duration: 0.2), value: hover)
        .popover(isPresented: $router.isPresented, arrowEdge: .bottom) { SettingsView(display: display, wall: wall, router: router) }
        .padding(16)
        .help("设置")
    }
}

private struct WallSourceOrderEditor: View {
    @ObservedObject var settings: WallSettings
    @State private var dragging: MusicPlatform?

    var body: some View {
        VStack(spacing: 6) {
            ForEach(Array(settings.platformOrder.enumerated()), id: \.element) { index, platform in
                HStack(spacing: 10) {
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(platform.displayName).font(.system(size: 13, weight: .medium))
                        .lineLimit(1).minimumScaleFactor(0.85)
                    Spacer(minLength: 4)
                    if index == 0 {
                        Text("默认优先")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(Color.primary.opacity(0.08)))
                    }
                    Button { settings.shift(platform, by: -1) } label: { Image(systemName: "chevron.up") }
                        .buttonStyle(.plain).disabled(index == 0).opacity(index == 0 ? 0.25 : 0.7)
                    Button { settings.shift(platform, by: 1) } label: { Image(systemName: "chevron.down") }
                        .buttonStyle(.plain)
                        .disabled(index == settings.platformOrder.count - 1)
                        .opacity(index == settings.platformOrder.count - 1 ? 0.25 : 0.7)
                }
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(dragging == platform ? 0.12 : 0.06)))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor.opacity(dragging == platform ? 0.6 : 0), lineWidth: 1))
                .contentShape(Rectangle())
                .onDrag {
                    dragging = platform
                    return NSItemProvider(object: platform.rawValue as NSString)
                }
                .onDrop(of: [UTType.text], delegate: WallSourceOrderDropDelegate(item: platform, settings: settings, dragging: $dragging))
            }
        }
    }
}

private struct WallSourceOrderDropDelegate: DropDelegate {
    let item: MusicPlatform
    let settings: WallSettings
    @Binding var dragging: MusicPlatform?

    func validateDrop(info: DropInfo) -> Bool { dragging != nil }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
    func performDrop(info: DropInfo) -> Bool {
        dragging = nil
        return true
    }
    func dropEntered(info: DropInfo) {
        guard let dragging, dragging != item,
              let from = settings.platformOrder.firstIndex(of: dragging),
              let to = settings.platformOrder.firstIndex(of: item) else { return }
        withAnimation(.easeInOut(duration: 0.15)) {
            settings.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        }
    }
}

private struct PlatformOrderEditor: View {
    @ObservedObject var settings: PlatformSettings
    @State private var dragging: MusicPlatform?

    var body: some View {
        VStack(spacing: 6) {
            ForEach(Array(settings.order.enumerated()), id: \.element) { index, platform in
                HStack(spacing: 10) {
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(platform.displayName).font(.system(size: 13, weight: .medium))
                    Spacer()
                    if index == 0 {
                        Text("默认优先")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(Color.primary.opacity(0.08)))
                    }
                    Button { settings.shift(platform, by: -1) } label: { Image(systemName: "chevron.up") }
                        .buttonStyle(.plain).disabled(index == 0).opacity(index == 0 ? 0.25 : 0.7)
                    Button { settings.shift(platform, by: 1) } label: { Image(systemName: "chevron.down") }
                        .buttonStyle(.plain)
                        .disabled(index == settings.order.count - 1)
                        .opacity(index == settings.order.count - 1 ? 0.25 : 0.7)
                }
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(dragging == platform ? 0.12 : 0.06)))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor.opacity(dragging == platform ? 0.6 : 0), lineWidth: 1))
                .contentShape(Rectangle())
                .onDrag {
                    dragging = platform
                    return NSItemProvider(object: platform.rawValue as NSString)
                }
                .onDrop(of: [UTType.text], delegate: PlatformOrderDropDelegate(item: platform, settings: settings, dragging: $dragging))
            }
        }
    }
}

private struct PlatformOrderDropDelegate: DropDelegate {
    let item: MusicPlatform
    let settings: PlatformSettings
    @Binding var dragging: MusicPlatform?

    func validateDrop(info: DropInfo) -> Bool { dragging != nil }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
    func performDrop(info: DropInfo) -> Bool {
        dragging = nil
        return true
    }
    func dropEntered(info: DropInfo) {
        guard let dragging, dragging != item,
              let from = settings.order.firstIndex(of: dragging),
              let to = settings.order.firstIndex(of: item) else { return }
        withAnimation(.easeInOut(duration: 0.15)) {
            settings.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        }
    }
}
