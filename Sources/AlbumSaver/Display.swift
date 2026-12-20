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
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    // 默认会把窗口挤到菜单栏下面, 导致顶栏露出原壁纸; 这里允许盖住整个屏幕
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

@MainActor
final class Core {
    static let shared = Core()
    let model = Model()
    let wall = WallModel()
    let display = DisplayController()
    private var started = false
    func start() {
        guard !started else { return }
        started = true
        model.start(); wall.reload()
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
    @AppStorage("tintMenuBar") var tintMenuBar = true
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
            Task { @MainActor in self?.rebuild() }
        }
        tint.restoreIfNeeded()   // 上次异常退出时还原壁纸
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.tint.restoreIfNeeded() }
        }
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.tint.restoreIfNeeded() }
                exit(0)
            }
            src.resume()
            sigSources.append(src)
        }
        idleTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkIdle() }
        }
        evaluate()
    }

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
        guard let core else { return }
        if tintMenuBar, shown == .desktop {
            // 只在进入时换一次固定的深色壁纸(让菜单栏文字保持白色), 颜色变化交给色条动画
            if !tint.active { tint.apply(colors: Array(repeating: Color(red: 0.04, green: 0.05, blue: 0.07), count: 9), darken: 0) }
        } else if tint.active { tint.restoreIfNeeded() }
    }

    /// 菜单里改了模式后调用
    func modeChanged() { dismissed = false; evaluate() }

    func evaluate() {
        guard let core else { return }
        let m = core.model.music
        let playing = m.playing, running = m.musicRunning
        defer { wasPlaying = playing }
        if shown == .overlay {
            if !playing && mode == .overlay { dismissed = false }
            return   // 全屏盖住期间只由用户操作退出
        }
        switch mode {
        case .off: hide()
        case .desktop: running ? show(.desktop) : hide()
        case .overlay:
            if !playing { dismissed = false }
            if playing && !wasPlaying && !dismissed { show(.overlay) }
            else if shown == .desktop { hide() }
        }
    }

    func showOverlayNow() { show(.overlay) }

    private func checkIdle() {
        guard autoSaver, shown != .overlay else { return }
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        if idle >= Double(idleMinutes * 60) { show(.overlay) }
    }

    private func rebuild() {
        let s = shown
        guard s != .none else { return }
        shown = .none; closeWindows(); show(s)
    }

    private func closeWindows() {
        windows.forEach { $0.orderOut(nil) }
        windows = []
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
            let f = screen.frame, vf = screen.visibleFrame
            let ins = EdgeInsets(top: f.maxY - vf.maxY, leading: vf.minX - f.minX, bottom: vf.minY - f.minY, trailing: f.maxX - vf.maxX)
            let host = NSHostingView(rootView: RootView(model: core.model, music: core.model.music, wall: core.wall, showControls: false,
                                                        style: kind == .desktop ? .desktop : .overlay,
                                                        insets: kind == .desktop ? ins : EdgeInsets()))
            host.frame = CGRect(origin: .zero, size: screen.frame.size)
            w.contentView = host
            w.setFrame(screen.frame, display: true)
            w.orderFrontRegardless()
            windows.append(w)
            // 菜单栏始终可见时, 在它上方放一条半透明渐变色条(菜单栏自动隐藏时不需要)
            let barH = f.maxY - vf.maxY
            if kind == .desktop, tintMenuBar, barH > 5 {
                let sw = SaverWindow(contentRect: NSRect(x: f.minX, y: f.maxY - barH, width: f.width, height: barH),
                                     styleMask: .borderless, backing: .buffered, defer: false, screen: screen)
                sw.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1)
                sw.isOpaque = false; sw.backgroundColor = .clear; sw.hasShadow = false
                sw.isReleasedWhenClosed = false; sw.ignoresMouseEvents = true
                sw.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
                let h = NSHostingView(rootView: MenuBarStrip(model: core.model))
                h.frame = CGRect(origin: .zero, size: CGSize(width: f.width, height: barH))
                sw.contentView = h
                sw.setFrame(NSRect(x: f.minX, y: f.maxY - barH, width: f.width, height: barH), display: true)
                sw.orderFrontRegardless()
                strips.append(sw)
            }
        }
        if kind == .desktop { scheduleTint() }
        NSLog("AS display show \(kind) windows=\(windows.count) strips=\(strips.count) level=\(level.rawValue) frames=\(windows.map { $0.frame }) screens=\(NSScreen.screens.map { $0.frame })")
        if kind == .overlay { beginOverlay() }
    }

    private func beginOverlay() {
        overlayStart = Date(); moved = 0
        NSCursor.hide()
        NSApp.activate(ignoringOtherApps: true)
        windows.first?.makeKey()
        let handler: (NSEvent) -> Bool = { [weak self] e in
            guard let self, Date().timeIntervalSince(self.overlayStart) > 1.0 else { return false }
            if e.type == .mouseMoved {
                self.moved += abs(e.deltaX) + abs(e.deltaY)
                return self.moved > 8
            }
            return true
        }
        let mask: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel, .mouseMoved]
        if let l = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] e in
            if handler(e) { Task { @MainActor in self?.dismissOverlay() }; return nil }
            return e
        }) { monitors.append(l) }
        if let g = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .scrollWheel, .mouseMoved, .keyDown], handler: { [weak self] e in
            if handler(e) { Task { @MainActor in self?.dismissOverlay() } }
        }) { monitors.append(g) }
    }

    func dismissOverlay() {
        guard shown == .overlay else { return }
        NSLog("AS display dismiss overlay")
        NSCursor.unhide()
        dismissed = true
        closeWindows(); shown = .none
        removeMonitors()
        evaluate()
    }

    private func removeMonitors() {
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors = []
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
