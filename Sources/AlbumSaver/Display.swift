import SwiftUI
import AppKit
import Combine
import ServiceManagement

enum DisplayMode: String, CaseIterable {
    case desktop = "桌面层(壁纸)"
    case overlay = "全屏盖住"
    case off = "关闭自动显示"
}

final class SaverWindow: NSWindow {
    var onEscape: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    // 默认会把窗口挤到菜单栏下面, 导致顶栏露出原壁纸; 这里允许盖住整个屏幕
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, let onEscape { onEscape(); return }
        super.keyDown(with: event)
    }
}

/// 设置页展示状态; 菜单栏的“设置…”和主窗口齿轮共用同一个入口
@MainActor
final class SettingsRouter: ObservableObject {
    @Published var isPresented = false
}

@MainActor
final class Core {
    static let shared = Core()
    let model = Model()
    let wall = WallModel()
    let display = DisplayController()
    let settings = SettingsRouter()
    private var started = false
    private var mainWindow: NSWindow?
    func showMainWindow() {
        if mainWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.isReleasedWhenClosed = false
            w.minSize = NSSize(width: 720, height: 450)
            w.backgroundColor = .black
            w.contentView = NSHostingView(rootView: ZStack(alignment: .topTrailing) {
                RootView(model: model, music: model.music, wall: wall)
                SettingsButton(display: display, wall: wall, router: settings)
            })
            w.center()
            mainWindow = w
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
                NSApp.setActivationPolicy(.accessory)
                Task { @MainActor in self?.settings.isPresented = false }
            }
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        mainWindow?.makeKeyAndOrderFront(nil)
    }

    /// 菜单栏“设置…”入口: 打开主窗口并弹出设置页
    func showSettings() {
        showMainWindow()
        DispatchQueue.main.async { self.settings.isPresented = true }
    }

    func start() {
        guard !started else { return }
        started = true
        model.start()
        display.start(core: self)
    }
}

@MainActor
final class DisplayController: ObservableObject {
    @AppStorage("displayModeV2") var modeRaw = DisplayMode.desktop.rawValue
    @AppStorage("idleMinutes") var idleMinutes = 5
    @AppStorage("autoSaver") var autoSaver = true
    var mode: DisplayMode { DisplayMode(rawValue: modeRaw) ?? .desktop }

    private enum Shown { case none, desktop, overlay }
    private var shown = Shown.none
    private var windows: [NSWindow] = []
    private var strips: [NSWindow] = []
    private weak var core: Core?
    private var bag = Set<AnyCancellable>()
    private var wasPlaying = false
    private var dismissed = false
    private var overlayStart = Date()
    private var monitors: [Any] = []
    private var moved: CGFloat = 0
    private var idleTimer: Timer?
    private let tint = MenuBarTint()
    private let controls = DesktopControls()
    private let mini = MiniPlayerController()
    let overlayUI = OverlayUIState()
    private var cursorHidden = false
    private var cursorTimer: Timer?
    private var escapeTimer: Timer?
    @AppStorage("tintMenuBar") var tintMenuBar = true
    @AppStorage("openMainOnLaunch") var openMainOnLaunch = true
    private var tintTask: Task<Void, Never>?
    private var sigSources: [DispatchSourceSignal] = []

    func start(core: Core) {
        self.core = core
        let m = core.model.music
        Publishers.CombineLatest(m.$musicRunning, m.$playing)
            .sink { [weak self] _, _ in DispatchQueue.main.async { self?.evaluate() } }
            .store(in: &bag)
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.screensMaybeChanged() }
        }
        // 上次异常退出时壁纸可能已被换过: 仍需要深色壁纸则沿用(避免先还原再替换造成闪亮), 否则还原
        if tint.currentIsTinted() {
            if tintMenuBar, mode == .desktop { tint.adoptExisting() } else { tint.restoreIfNeeded() }
        }
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { exit(0) }
                    self.shutdown { exit(0) }
                }
            }
            src.resume()
            sigSources.append(src)
        }
        idleTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkIdle() }
        }
        observeLock()
        lastScreens = NSScreen.screens.map { "\($0.frame)" }.joined(separator: ";")
        evaluate()
    }

    private var shuttingDown = false
    private var shutdownCompletions: [() -> Void] = []
    /// 渐隐退出: 先在窗口遮挡下还原壁纸, 再把窗口淡出, 最后才结束进程
    func shutdown(completion: @escaping () -> Void) {
        // 退出过程中再次收到退出请求(例如退出动画期间又点退出/SIGTERM), 把回调排队, 等这次退出完成一起回复
        if shuttingDown {
            shutdownCompletions.append(completion)
            return
        }
        shuttingDown = true
        shutdownCompletions = [completion]
        let hasWindows = !windows.isEmpty
        controls.detach()
        mini.detach()
        core?.wall.cancelLoading()
        removeMonitors()
        cursorTimer?.invalidate(); cursorTimer = nil
        if cursorHidden { NSCursor.unhide(); cursorHidden = false }
        overlayUI.hideClose()
        if tint.needsRestore { tint.restoreIfNeeded() }
        guard hasWindows else { finishShutdown(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            self.closeWindows(duration: 1.6)
            self.shown = .none
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { self.finishShutdown() }
        }
    }

    private func finishShutdown() {
        let completions = shutdownCompletions
        shutdownCompletions = []
        completions.forEach { $0() }
    }

    // 锁屏时还原原壁纸(锁屏界面使用桌面壁纸), 解锁后再换回
    private func observeLock() {
        let c = DistributedNotificationCenter.default()
        c.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.restoreOnLock, self.tint.active else { return }
                NSLog("AS lock: restore wallpaper"); self.tint.restoreIfNeeded(); self.lockedRestored = true
            }
        }
        c.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.lockedRestored else { return }
                self.lockedRestored = false
                NSLog("AS unlock: re-apply tint"); self.syncTint()
            }
        }
    }
    private var lockedRestored = false
    @AppStorage("restoreOnLock") var restoreOnLock = true

    /// 颜色动画(3 秒)结束后再更新壁纸, 避免连续换图
    func scheduleTint() {
        tintTask?.cancel()
        tintTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled else { return }
            syncTint()
        }
    }
    func syncTint() {
        guard let core, !shuttingDown else { return }
        if tintMenuBar, shown == .desktop {
            // 只在进入时换一次固定的深色壁纸(让菜单栏文字保持白色), 颜色变化交给色条动画
            if !tint.active { tint.apply(colors: Array(repeating: Color(red: 0.016, green: 0.02, blue: 0.027), count: 9), darken: 0) }
        } else if tint.needsRestore { tint.restoreIfNeeded() }
    }

    /// 菜单里改了模式后调用
    func modeChanged() { dismissed = false; evaluate() }

    func evaluate() {
        guard let core, !shuttingDown else { return }
        let m = core.model.music
        let playing = m.playing, running = m.musicRunning
        defer { wasPlaying = playing }
        if shown == .overlay {
            if !playing && mode == .overlay { dismissed = false }
            return   // 全屏盖住期间只由用户操作退出
        }
        switch mode {
        case .off:
            mini.hide()
            hide()
        case .desktop:
            if playing {
                mini.hide()
                show(.desktop)
            } else if running {
                // 暂停期间保留桌面封面墙, 同时把进度条收成左上角迷你条
                let from = controls.currentFrame
                let miniScreen = controls.currentScreen
                show(.desktop)
                if m.track != nil {
                    showMini(music: m, from: from, screen: miniScreen)
                } else {
                    mini.hide()
                }
            } else {
                // 关闭 Music 后: 还原壁纸, 把进度条滑到左上角迷你条
                let from = controls.currentFrame
                let miniScreen = controls.currentScreen
                if shown == .desktop { hide() }
                showMini(music: m, from: from, screen: miniScreen)
            }
        case .overlay:
            if !playing { dismissed = false }
            if playing && !wasPlaying && !dismissed {
                mini.hide()
                show(.overlay)
            } else if shown == .desktop {
                hide()
            }
            if !playing && m.track != nil {
                showMini(music: m, from: nil, screen: controls.currentScreen)
            } else if playing && shown != .overlay && dismissed {
                mini.hide()
            } else if !playing {
                mini.hide()
            }
        }
    }

    /// 只在有曲目信息时显示左上角迷你条; 没有曲目则不出现
    private func showMini(music: MusicBridge, from: CGRect?, screen: NSScreen?) {
        guard music.track != nil else { mini.hide(); return }
        mini.show(music: music, from: from, screen: screen) { [weak self] action in
            self?.handleMiniAction(action)
        }
    }

    private func handleMiniAction(_ action: MiniPlaybackAction) {
        guard let core else { return }
        dismissed = false
        let m = core.model.music
        m.performFromMini(action)
        // 如果 Music 没能在几秒内播放起来, 把迷你条重新显示出来, 避免无从操作
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self, let core = self.core, !self.shuttingDown else { return }
            let m = core.model.music
            if !m.playing, self.shown != .overlay, self.mode != .off, m.track != nil {
                self.showMini(music: m, from: nil, screen: self.controls.currentScreen)
            }
        }
    }

    func showOverlayNow() { show(.overlay) }

    private func checkIdle() {
        guard autoSaver, shown != .overlay else { return }
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        if idle >= Double(idleMinutes * 60) { show(.overlay) }
    }

    private var lastScreens = ""
    private func screenSignature() -> String {
        NSScreen.screens.map { "\($0.frame)|\($0.visibleFrame.origin.y)" }.joined(separator: ";")
    }
    /// 只有显示器数量/尺寸真的变了才重建; 切换 Dock 图标、打开主窗口等造成的通知忽略
    private func screensMaybeChanged() {
        let sig = NSScreen.screens.map { "\($0.frame)" }.joined(separator: ";")
        guard sig != lastScreens else { return }
        lastScreens = sig
        rebuild()
    }

    private func rebuild() {
        let s = shown
        guard s != .none else { return }
        shown = .none; closeWindows(); show(s)
    }

    private func closeWindows(duration: TimeInterval = 0.8) {
        let old = windows
        NSAnimationContext.runAnimationGroup({ c in c.duration = duration; old.forEach { $0.animator().alphaValue = 0 } },
                                             completionHandler: { old.forEach { $0.orderOut(nil) } })
        windows = []
        controls.detach()
        strips.forEach { $0.orderOut(nil) }
        strips = []
    }

    private func hide() {
        guard shown != .none else { return }
        closeWindows(); shown = .none
        removeMonitors()
        syncTint()
    }

    private func show(_ kind: Shown) {
        guard let core, kind != .none, shown != kind else { return }
        closeWindows(); removeMonitors()
        shown = kind
        let level: NSWindow.Level = kind == .desktop
            ? NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 1)
            : .screenSaver
        for screen in NSScreen.screens {
            let w = SaverWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false, screen: screen)
            w.level = level
            w.isOpaque = true
            w.backgroundColor = .black
            w.hasShadow = false
            w.isReleasedWhenClosed = false
            w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
            w.ignoresMouseEvents = (kind == .desktop)
            if kind == .overlay {
                w.onEscape = { [weak self] in Task { @MainActor in self?.dismissOverlay() } }
            }
            let f = screen.frame, vf = screen.visibleFrame
            let ins = EdgeInsets(top: f.maxY - vf.maxY, leading: vf.minX - f.minX, bottom: vf.minY - f.minY, trailing: f.maxX - vf.maxX)
            // 全屏盖住时也在画面里显示进度条/上一首/播放/下一首都可点击; 桌面层用独立控制条面板
            let root = RootView(model: core.model, music: core.model.music, wall: core.wall,
                                showControls: kind == .overlay,
                                style: kind == .desktop ? .desktop : .overlay,
                                insets: kind == .desktop ? ins : EdgeInsets(),
                                onControlsFrame: kind == .desktop ? { [weak self] f in self?.controls.update(f) } : nil)
            let host = NSHostingView(rootView: ZStack(alignment: .topLeading) {
                root
                if kind == .overlay { OverlayCloseButton(state: overlayUI) { [weak self] in self?.dismissOverlay() } }
            })
            host.frame = CGRect(origin: .zero, size: screen.frame.size)
            w.contentView = host
            w.setFrame(screen.frame, display: true)
            w.alphaValue = 0
            w.orderFrontRegardless()
            // 桌面层等布局算好再淡入; 全屏盖住立即淡入(否则用户先看到下面的窗口)
            let delay = kind == .desktop ? 0.6 : 0.0
            let dur = kind == .desktop ? 1.8 : 0.35
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                NSAnimationContext.runAnimationGroup { c in c.duration = dur; w.animator().alphaValue = 1 }
            }
            windows.append(w)
        }
        if kind == .desktop {
            syncTint()
            controls.onFullscreen = { [weak self] in self?.showOverlayNow() }
            if let s = NSScreen.main ?? NSScreen.screens.first { controls.attach(core: core, screen: s) }
        }
        NSLog("AS display show \(kind) windows=\(windows.count) strips=\(strips.count) level=\(level.rawValue) frames=\(windows.map { $0.frame }) screens=\(NSScreen.screens.map { $0.frame })")
        if kind == .overlay { beginOverlay() }
    }

    private func beginOverlay() {
        overlayStart = Date()
        overlayUI.showClose()
        scheduleCursorHide()
        // 确保全屏窗口真正拿到键盘焦点(全屏只能用 Esc 退出, 没有焦点时 local 监听收不到按键)
        ensureOverlayFocus(attempt: 0)
        startEscapeFallback()
        // 全屏盖住只能用 Esc 退出(鼠标移动、点击都不会退出, 避免误触)
        // 鼠标移动改为在下面的 10Hz 定时器里比较位置, 不再为每个 mouseMoved 事件创建 Task
        lastOverlayMouse = NSEvent.mouseLocation
        if let l = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] e in
            guard e.keyCode == 53 else { return e }
            MainActor.assumeIsolated { self?.dismissOverlay() }
            return nil
        } { monitors.append(l) }
        if let g = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] e in
            guard e.keyCode == 53 else { return }
            MainActor.assumeIsolated { self?.dismissOverlay() }
        } { monitors.append(g) }
    }

    /// 把键盘焦点交给全屏窗口(优先鼠标所在屏幕)。刚激活时焦点可能延迟生效, 所以带重试。
    private func ensureOverlayFocus(attempt: Int) {
        guard shown == .overlay else { return }
        if let key = NSApp.keyWindow, windows.contains(key) { return }
        NSApp.activate(ignoringOtherApps: true)
        let mouse = NSEvent.mouseLocation
        let target = windows.first { $0.frame.contains(mouse) } ?? windows.first
        target?.makeKeyAndOrderFront(nil)
        if attempt < 4 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                self?.ensureOverlayFocus(attempt: attempt + 1)
            }
        }
    }

    private var lastOverlayMouse: NSPoint?

    /// 10Hz 轻量定时器: ① 兜底查询 Esc 按键状态(没给"辅助功能/输入监控"权限时全局键盘监听不会回调)
    /// ② 检测鼠标是否移动以显示/隐藏光标与关闭按钮(替代 mouseMoved 事件监听)
    private func startEscapeFallback() {
        escapeTimer?.invalidate()
        escapeTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.shown == .overlay else { return }
                let loc = NSEvent.mouseLocation
                if self.lastOverlayMouse != loc {
                    self.lastOverlayMouse = loc
                    if Date().timeIntervalSince(self.overlayStart) > 0.2 { self.cursorMoved() }
                }
                guard Date().timeIntervalSince(self.overlayStart) > 0.3 else { return }
                if CGEventSource.keyState(.combinedSessionState, key: 53) {
                    NSLog("AS overlay: Esc detected by key-state fallback")
                    self.dismissOverlay()
                }
            }
        }
    }

    private func cursorMoved() {
        if cursorHidden { NSCursor.unhide(); cursorHidden = false }
        overlayUI.showClose()
        scheduleCursorHide()
    }
    private func scheduleCursorHide() {
        cursorTimer?.invalidate()
        cursorTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.shown == .overlay else { return }
                if !self.cursorHidden { NSCursor.hide(); self.cursorHidden = true }
                self.overlayUI.hideClose()
            }
        }
    }

    func dismissOverlay() {
        guard shown == .overlay else { return }
        NSLog("AS display dismiss overlay")
        cursorTimer?.invalidate(); cursorTimer = nil
        if cursorHidden { NSCursor.unhide(); cursorHidden = false }
        dismissed = true
        closeWindows(); shown = .none
        removeMonitors()
        evaluate()
    }

    private func removeMonitors() {
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors = []
        escapeTimer?.invalidate()
        escapeTimer = nil
    }
}

struct MenuBarStrip: View {
    @ObservedObject var model: Model
    var body: some View {
        let c = model.colors.count == 9 ? model.colors : Array(repeating: Color(white: 0.1), count: 9)
        ZStack {
            LinearGradient(colors: [c[0], c[1], c[2]], startPoint: .leading, endPoint: .trailing)
            Color.black.opacity(0.4)
        }
        .opacity(0.62)
        .animation(.easeInOut(duration: 3), value: model.colors)
    }
}

@MainActor
final class OverlayUIState: ObservableObject {
    @Published var closeVisible = true
    func showClose() { closeVisible = true }
    func hideClose() { closeVisible = false }
}

/// 全屏左上角关闭按钮: 鼠标一动就浮现, 静止后淡出
struct OverlayCloseButton: View {
    @ObservedObject var state: OverlayUIState
    var action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 38, height: 38)
                .background(Circle().fill(.black.opacity(hover ? 0.65 : 0.4)))
                .overlay(Circle().stroke(.white.opacity(0.25), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .padding(.top, 44).padding(.leading, 26)
        .opacity(state.closeVisible || hover ? 1 : 0)
        .animation(.easeInOut(duration: 0.35), value: state.closeVisible)
        .help("退出全屏 (Esc)")
    }
}
