import SwiftUI
import AppKit
import ServiceManagement
import UniformTypeIdentifiers

struct SettingsView: View {
    @ObservedObject var display: DisplayController
    @ObservedObject var wall: WallModel
    @State private var loginItem = SMAppService.mainApp.status == .enabled
    @State private var loginNote = ""
    @AppStorage(LyricsSettings.allowUnofficialKey) private var allowUnofficialLyrics = false
    @AppStorage(Appearance.wallBrightnessKey) private var wallBrightness = Appearance.defaultWallBrightness
    @AppStorage(Appearance.musicBrightnessKey) private var musicBrightness = Appearance.defaultMusicBrightness
    @ObservedObject private var platformSettings = PlatformSettings.shared

    var body: some View {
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
            }

            GroupBox("音乐平台") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("支持 Apple Music、QQ音乐、网易云音乐、Spotify。哪个平台开始播放就显示哪个；多个平台同时在播放时优先显示最近开始播放的平台，之后按下面顺序选。拖动调整顺序，越靠上优先级越高。")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    PlatformOrderEditor(settings: platformSettings)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
            }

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
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("允许使用非官方歌词源（网易云）", isOn: $allowUnofficialLyrics)
                    Text("默认关闭，仅使用 LRCLIB 公开接口。开启后会把歌名和歌手名发送到 music.163.com（不发送账号信息），用于补充部分中日韩歌曲歌词；该接口非官方，可能随时失效。")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
            }

            HStack {
                Button("立即全屏") { display.showOverlayNow() }
                Button("导入图片…") {
                    let p = NSOpenPanel()
                    p.allowsMultipleSelection = true; p.canChooseDirectories = true; p.canChooseFiles = true
                    p.allowedContentTypes = [.image]
                    if p.runModal() == .OK { wall.importImages(p.urls.flatMap(RootView.expand)) }
                }
                Button("刷新封面墙") { wall.reload() }
            }
            }
            .padding(20)
            .frame(width: 460, alignment: .leading)
        }
        .frame(width: 460, height: 640)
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
        .popover(isPresented: $router.isPresented, arrowEdge: .bottom) { SettingsView(display: display, wall: wall) }
        .padding(16)
        .help("设置")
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
