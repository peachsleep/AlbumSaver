import SwiftUI
import AppKit

@MainActor
final class SaverController: ObservableObject {
    @AppStorage("idleMinutes") var idleMinutes = 5
    @AppStorage("autoSaver") var autoSaver = true
    @Published var saverActive = false
    private var timer: Timer?
    private var monitor: Any?
    private var enteredAt = Date()
    private var window: NSWindow? { NSApp.windows.first { $0.canBecomeMain } }

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.check() }
        }
    }

    private func check() {
        guard autoSaver, !saverActive else { return }
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        if idle >= Double(idleMinutes * 60) { enter() }
    }

    func enter() {
        guard !saverActive, let w = window else { return }
        saverActive = true
        enteredAt = Date()
        NSApp.activate(ignoringOtherApps: true)
        if !w.styleMask.contains(.fullScreen) { w.toggleFullScreen(nil) }
        NSCursor.hide()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel, .mouseMoved]) { [weak self] e in
            guard let self, Date().timeIntervalSince(self.enteredAt) > 1.0 else { return e }
            if e.type == .mouseMoved, abs(e.deltaX) + abs(e.deltaY) < 3 { return e }
            self.exit()
            return nil
        }
    }

    func exit() {
        guard saverActive else { return }
        saverActive = false
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
        NSCursor.unhide()
        if let w = window, w.styleMask.contains(.fullScreen) { w.toggleFullScreen(nil) }
    }
}

struct RootView: View {
    @ObservedObject var model: Model
    @ObservedObject var music: MusicBridge
    @ObservedObject var wall: WallModel
    @ObservedObject var saver: SaverController
    var body: some View {
        let showNow = music.playing && music.track != nil
        ZStack {
            if showNow {
                NowPlayingView(m: model, music: music, showControls: !saver.saverActive).transition(.opacity)
            } else {
                CoverWallView(wall: wall).transition(.opacity)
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

@main
struct AlbumSaverApp: App {
    @StateObject private var model = Model()
    @StateObject private var wall = WallModel()
    @StateObject private var saver = SaverController()

    var body: some Scene {
        WindowGroup {
            RootView(model: model, music: model.music, wall: wall, saver: saver)
                .frame(minWidth: 720, minHeight: 450)
                .onAppear {
                    model.start(); wall.reload(); saver.start()
                    if CommandLine.arguments.contains("-debugResize") {
                        for (i, sz) in [CGSize(width: 1400, height: 900), CGSize(width: 800, height: 500), CGSize(width: 1100, height: 700)].enumerated() {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 3 + Double(i) * 6) {
                                NSApp.windows.first { $0.canBecomeMain }?.setContentSize(sz)
                            }
                        }
                    }
                }
        }
        .windowStyle(.hiddenTitleBar)

        MenuBarExtra("AlbumSaver", systemImage: "music.note.tv") {
            Button("立即启动屏保") { saver.enter() }
            Button("导入图片…") { pick() }
            Button("刷新封面墙") { wall.reload() }
            Divider()
            Toggle("空闲时自动启动", isOn: saver.$autoSaver)
            Picker("空闲时间", selection: saver.$idleMinutes) {
                ForEach([1, 2, 5, 10, 15, 30], id: \.self) { Text("\($0) 分钟").tag($0) }
            }
            Divider()
            Button("退出") { NSApp.terminate(nil) }
        }
    }

    @MainActor private func pick() {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true; p.canChooseDirectories = true; p.canChooseFiles = true
        p.allowedContentTypes = [.image]
        if p.runModal() == .OK { wall.importImages(p.urls.flatMap(RootView.expand)) }
    }
}
