import SwiftUI
import AppKit
import ServiceManagement

struct RootView: View {
    @ObservedObject var model: Model
    @ObservedObject var music: MusicBridge
    @ObservedObject var wall: WallModel
    var showControls = true
    var style: ViewStyle = .window
    var insets = EdgeInsets()
    var body: some View {
        let showNow = music.playing && music.track != nil
        ZStack {
            if showNow {
                NowPlayingView(m: model, music: music, showControls: showControls, style: style, insets: insets).transition(.opacity)
            } else {
                CoverWallView(wall: wall, style: style, insets: insets).transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 1.5), value: showNow)
        .background(Color.black)
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            for p in providers {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    if let url { Task { @MainActor in wall.importImages(Self.expand(url)) } }
                }
            }
            return true
        }
    }
    nonisolated static func expand(_ u: URL) -> [URL] {
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir)
        guard isDir.boolValue else { return [u] }
        return (FileManager.default.enumerator(at: u, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { ["jpg", "jpeg", "png", "heic", "tiff", "webp"].contains($0.pathExtension.lowercased()) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) {
        MainActor.assumeIsolated { Core.shared.start() }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { false }
}

struct MenuContent: View {
    @ObservedObject var display: DisplayController
    @Environment(\.openWindow) private var openWindow
    @State private var loginItem = SMAppService.mainApp.status == .enabled
    var body: some View {
        let core = Core.shared
        Button("打开主窗口") { openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }
        Button("立即启动全屏屏保") { display.showOverlayNow() }
        Divider()
        Picker("Music 播放时", selection: Binding(get: { display.mode }, set: { display.modeRaw = $0.rawValue; display.modeChanged() })) {
            ForEach(DisplayMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        Toggle("菜单栏跟随画面变色(会替换桌面壁纸,关闭后还原)", isOn: Binding(get: { display.tintMenuBar }, set: { display.tintMenuBar = $0; display.syncTint() }))
        Toggle("空闲时自动全屏", isOn: display.$autoSaver)
        Picker("空闲时间", selection: display.$idleMinutes) {
            ForEach([1, 2, 5, 10, 15, 30], id: \.self) { Text("\($0) 分钟").tag($0) }
        }
        Toggle("开机自动启动", isOn: Binding(get: { loginItem }, set: { on in
            do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
            catch { NSLog("AS login item error: \(error)") }
            loginItem = SMAppService.mainApp.status == .enabled
        }))
        Divider()
        Button("导入图片…") {
            let p = NSOpenPanel()
            p.allowsMultipleSelection = true; p.canChooseDirectories = true; p.canChooseFiles = true
            p.allowedContentTypes = [.image]
            NSApp.activate(ignoringOtherApps: true)
            if p.runModal() == .OK { core.wall.importImages(p.urls.flatMap(RootView.expand)) }
        }
        Button("刷新封面墙") { core.wall.reload() }
        Divider()
        Button("退出") { NSApp.terminate(nil) }
    }
}

@main
struct AlbumSaverApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("AlbumSaver", id: "main") {
            RootView(model: Core.shared.model, music: Core.shared.model.music, wall: Core.shared.wall)
                .frame(minWidth: 720, minHeight: 450)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultLaunchBehavior(.suppressed)

        MenuBarExtra("AlbumSaver", systemImage: "music.note.tv") {
            MenuContent(display: Core.shared.display)
        }
    }
}
