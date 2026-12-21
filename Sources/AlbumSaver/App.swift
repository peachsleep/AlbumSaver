import SwiftUI
import AppKit

struct RootView: View {
    @ObservedObject var model: Model
    @ObservedObject var music: MusicBridge
    @ObservedObject var wall: WallModel
    @ObservedObject var surface: WindowSurface
    var body: some View {
        let style = surface.style
        // 全屏盖住时即使暂停也保留正在播放画面(带进度条/播放控制), 方便直接在全屏里恢复播放;
        // 桌面层暂停时默认回到封面墙, 点击迷你条后 showPausedCard 让桌面层也显示暂停中的播放画面
        let pausedCard = style == .desktop && model.showPausedCard && music.musicRunning && music.track != nil
        let showNow = music.musicRunning && music.track != nil && (music.playing || style == .overlay || pausedCard)
        ZStack {
            // 封面墙常驻在播放画面下方(Opacity 0): 暂停/恢复时只做 GPU 透明度交叉淡化,
            // 不再临时创建封面墙视图和上百个图层, 避免暂停瞬间掉帧
            if music.ready {
                CoverWallView(wall: wall, style: style, insets: surface.insets)
                    .opacity(showNow ? 0 : 1)
                    .allowsHitTesting(!showNow)
            } else if !showNow {
                Color.black
            }
            if showNow {
                NowPlayingView(m: model, music: music, showControls: surface.showControls, style: style,
                               insets: surface.insets, onControlsFrame: surface.onControlsFrame).transition(.opacity)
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
            .filter { ["jpg", "jpeg", "png", "heic", "heif", "tif", "tiff", "webp", "bmp", "gif"].contains($0.pathExtension.lowercased()) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) {
        MainActor.assumeIsolated {
            Core.shared.start()
            if Core.shared.display.openMainOnLaunch && !Core.shared.onboarding.isPresented { Core.shared.showMainWindow() }
        }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let ok = MainActor.assumeIsolated { () -> Bool in
            Core.shared.display.shutdown { NSApp.reply(toApplicationShouldTerminate: true) }
            return true
        }
        return ok ? .terminateLater : .terminateNow
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainActor.assumeIsolated { Core.shared.showMainWindow() }
        return true
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { false }
}

/// 菜单栏只放快捷操作; 所有设置项统一在主窗口的齿轮设置页里, 避免两处重复维护
struct MenuContent: View {
    @ObservedObject var display: DisplayController
    var body: some View {
        let core = Core.shared
        Button("打开主窗口") { core.showMainWindow() }
        Button("设置…") { core.showSettings() }
        Button("立即全屏") { display.showOverlayNow() }
        Divider()
        Button("导入图片…") { core.wall.pickImagesAndImport() }
        Button("刷新封面墙") { core.wall.reload() }
        Divider()
        Button("使用引导…") { core.showOnboarding() }
        Divider()
        Button("退出") { NSApp.terminate(nil) }
    }
}

@main
struct AlbumSaverApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra("AlbumSaver", systemImage: "music.note.tv") {
            MenuContent(display: Core.shared.display)
        }
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("关于 AlbumSaver") { NSApp.orderFrontStandardAboutPanel(nil) }
            }
            CommandGroup(after: .appInfo) {
                Button("设置…") { Core.shared.showSettings() }
                    .keyboardShortcut(",", modifiers: .command)
                Button("使用引导…") { Core.shared.showOnboarding() }
            }
            CommandGroup(replacing: .appVisibility) {
                Button("隐藏 AlbumSaver") { NSApp.hide(nil) }
                    .keyboardShortcut("h", modifiers: .command)
                Button("隐藏其他") { NSApp.hideOtherApplications(nil) }
                    .keyboardShortcut("h", modifiers: [.command, .option])
                Button("全部显示") { NSApp.unhideAllApplications(nil) }
            }
            CommandGroup(replacing: .appTermination) {
                Button("退出 AlbumSaver") { NSApp.terminate(nil) }
                    .keyboardShortcut("q", modifiers: .command)
            }
            CommandGroup(replacing: .help) {
                Button("使用引导…") { Core.shared.showOnboarding() }
                Button("打开设置…") { Core.shared.showSettings() }
            }
        }
    }
}
