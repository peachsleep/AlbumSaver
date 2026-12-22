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
    /// 引导模式下用来让设置页滚动到指定板块 / 高亮当前板块
    @Published var scrollTarget: String?
    @Published var highlight: String?
}

enum SurfaceKind { case window, desktop, overlay }

/// 控制某个窗口里 RootView 的呈现方式(主窗口 / 桌面层 / 全屏盖住)以及切换不重建视图
@MainActor
final class WindowSurface: ObservableObject {
    @Published var kind: SurfaceKind
    @Published var insets: EdgeInsets
    var onControlsFrame: ((CGRect?) -> Void)?

    init(kind: SurfaceKind, insets: EdgeInsets = EdgeInsets(), onControlsFrame: ((CGRect?) -> Void)? = nil) {
        self.kind = kind
        self.insets = insets
        self.onControlsFrame = onControlsFrame
    }

    var style: ViewStyle {
        switch kind {
        case .window: return .window
        case .desktop: return .desktop
        case .overlay: return .overlay
        }
    }

    var showControls: Bool { kind != .desktop }
}

@MainActor
final class Core {
    static let shared = Core()
    let model = Model()
    let wall = WallModel()
    let display = DisplayController()
    let settings = SettingsRouter()
    let onboarding = OnboardingRouter()
    let tour = GuidedTourController()
    private var started = false
    private var mainWindow: NSWindow?

    var mainWindowFrame: NSRect? { mainWindow?.frame }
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
            let surface = WindowSurface(kind: .window)
            w.contentView = NSHostingView(rootView: MainRootView(model: model, wall: wall, display: display,
                                                                 settings: settings, onboarding: onboarding,
                                                                 surface: surface))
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

    /// 菜单栏“使用引导…”入口: 打开主窗口并重新显示引导
    func showOnboarding() {
        if tour.isActive { tour.finish() }
        showMainWindow()
        DispatchQueue.main.async { self.onboarding.isPresented = true }
    }

    func start() {
        guard !started else { return }
        started = true
        wall.bind(music: model.music)
        model.start()
        display.start(core: self)
        // 首次启动: 自动打开主窗口并显示使用引导
        if onboarding.presentIfFirstLaunch() {
            showMainWindow()
        } else if !UserDefaults.standard.bool(forKey: GuidedTourController.doneKey) {
            // 老用户升级后还没看过新版设置引导: 启动时自动展示一次
            showMainWindow()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
                self?.tour.start()
            }
        }
    }
}

/// 主窗口根视图: 播放/封面墙内容 + 右上角设置按钮, 并挂载首次使用引导
struct MainRootView: View {
    @ObservedObject var model: Model
    @ObservedObject var wall: WallModel
    @ObservedObject var display: DisplayController
    @ObservedObject var settings: SettingsRouter
    @ObservedObject var onboarding: OnboardingRouter
    var surface: WindowSurface

    var body: some View {
        ZStack(alignment: .topTrailing) {
            RootView(model: model, music: model.music, wall: wall, surface: surface)
            SettingsButton(display: display, wall: wall, router: settings)
        }
        .sheet(isPresented: $onboarding.isPresented) {
            OnboardingView(router: onboarding)
        }
    }
}

@MainActor
final class DisplayController: ObservableObject {
    @AppStorage("displayModeV2") var modeRaw = DisplayMode.desktop.rawValue
    @AppStorage("idleMinutes") var idleMinutes = 5
    @AppStorage("autoSaver") var autoSaver = true
    var mode: DisplayMode { DisplayMode(rawValue: modeRaw) ?? .desktop }

    private enum Shown { case none, desktop, overlay }
    private struct DisplayWindow {
        let window: SaverWindow
        let surface: WindowSurface
        let screen: NSScreen
    }
    private var shown = Shown.none
    /// 当前窗口实际呈现的类型(用于桌面层↔全屏盖住时原地复用窗口, 不重建封面墙)
    private var windowKind = Shown.none
    private var windows: [DisplayWindow] = []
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
    private var repairTask: Task<Void, Never>?
    private var repairGeneration = 0
    private var restyleTask: Task<Void, Never>?
    private var restyling = false
    private var lastRestyleOK = false
    private var lastLockedState: Bool?
    private var startedAt = Date()
    private var lastApplyAt = Date.distantPast
    private var activityToken: NSObjectProtocol?
    private var sigSources: [DispatchSourceSignal] = []

    func start(core: Core) {
        self.core = core
        startedAt = Date()
        let m = core.model.music
        Publishers.CombineLatest(m.$musicRunning, m.$playing)
            .sink { [weak self] _, _ in DispatchQueue.main.async { self?.evaluate() } }
            .store(in: &bag)
        // 有/无歌词切换时画面整体平移, 单独面板绘制的桌面控制条直接绑定同一个状态变化,
        // 不做 runloop 转发, 和控制条占位区在同一帧内按同样的 0.8s easeInOut 一起移动
        core.model.$centerStage
            .dropFirst()
            .sink { [weak self] centered in
                MainActor.assumeIsolated { self?.controls.animateCenterStage(centered) }
            }
            .store(in: &bag)
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.screensMaybeChanged() }
        }
        // 上次异常退出时壁纸可能已被换过: 仍需要深色壁纸则沿用(避免先还原再替换造成闪亮), 否则还原
        if tint.currentIsTinted() {
            if tintMenuBar, mode == .desktop { tint.adoptExisting() } else { tint.restoreIfNeeded() }
        }
        // 防止锁屏/熄屏期间 App Nap 把定时检查节流掉; 长时间锁屏后唤醒仍能及时补回深色壁纸
        if activityToken == nil {
            activityToken = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep],
                reason: "Keep AlbumSaver desktop wallpaper tint in sync")
        }
        // 切换 Space / 睡眠唤醒 / 解锁后检查: 新 Space 或系统重载壁纸时补回深色壁纸。
        // 系统在解锁后会延迟一小段时间再写回自己的壁纸配置, 所以解锁/唤醒后分几次检查, 而不是只看一次
        let wsc = NSWorkspace.shared.notificationCenter
        // 切换 Space 后系统会换成该 Space 原来的壁纸, 用新的染色图重新设置一次当前桌面
        wsc.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                TintLog.write("event activeSpaceDidChange")
                self?.scheduleForcedTintSync([0.25, 1.0, 2.5], restyle: true)
            }
        }
        // 睡眠/熄屏唤醒后系统可能延迟一段时间才把壁纸换回原图: 无条件强制重设几次(新文件名),
        // 不能只看 Index.plist 是否指向染色图——系统可能配置已改但画面没刷新
        for name in [NSWorkspace.didWakeNotification,
                     NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.sessionDidBecomeActiveNotification] {
            wsc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    TintLog.write("event \(name.rawValue) locked=\(self?.sessionIsLocked() ?? false)")
                    self?.scheduleForcedTintSync([0.7, 2.2, 5.0, 12.0], restyle: true)
                }
            }
        }
        wsc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.repairTask?.cancel() }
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
        TintLog.write("---- app started mode=\(mode) tintMenuBar=\(tintMenuBar) autoSaver=\(autoSaver) idleMinutes=\(idleMinutes) locked=\(sessionIsLocked()) front=\(NSWorkspace.shared.frontmostApplication?.localizedName ?? "nil") screens=\(NSScreen.screens.count) configTinted=\(tint.currentIsTinted())")
        observeLock()
        lastScreens = NSScreen.screens.map { "\($0.frame)" }.joined(separator: ";")
        evaluate()
        // 启动后也强制重设一次深色壁纸, 避免上次异常退出/锁屏留下的"配置是染色但画面是原壁纸"状态
        scheduleForcedTintSync([1.0, 3.0])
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
        repairTask?.cancel(); repairTask = nil
        restyleTask?.cancel(); restyleTask = nil
        tintTask?.cancel(); tintTask = nil
        if let activityToken {
            ProcessInfo.processInfo.endActivity(activityToken)
            self.activityToken = nil
        }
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
        MediaRemoteHelper.shared.shutdown()
        let completions = shutdownCompletions
        shutdownCompletions = []
        completions.forEach { $0() }
    }

    // 锁屏时先还原原壁纸(锁屏界面使用桌面壁纸, 保留深色渐变会让整个锁屏只剩一片黑),
    // 解锁后再强制换回深色壁纸并多次重试(长时间锁屏后系统可能延迟写回自己的壁纸配置)
    private func observeLock() {
        let c = DistributedNotificationCenter.default()
        c.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                TintLog.write("event screenIsLocked ordered=2 locked=\(self?.sessionIsLocked() ?? false)")
                self?.repairTask?.cancel()
                self?.restyleTask?.cancel()
                self?.restoreForLock()
            }
        }
        c.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                TintLog.write("event screenIsUnlocked ordered=2 locked=\(self?.sessionIsLocked() ?? false) shown=\(String(describing: self?.shown))")
                // 解锁后强制重设多次(含较长延迟), 覆盖系统延迟写回原壁纸/解锁初期屏幕未就绪等情况;
                // 首次成功后还会切一次前台应用, 让系统重新计算菜单栏外观(系统有时会沿用锁屏前旧壁纸的样式)
                self?.scheduleForcedTintSync([0.8, 2.5, 5.0, 9.0, 15.0, 25.0, 40.0, 60.0], restyle: true)
            }
        }
    }

    /// 锁屏瞬间还原原壁纸, 让锁屏界面显示用户自己的壁纸; 停掉延迟染色任务, 解锁后再自动换回
    private func restoreForLock() {
        guard tint.needsRestore else {
            TintLog.write("restoreForLock skipped: needsRestore=false active=\(tint.active) configTinted=\(tint.currentIsTinted())")
            return
        }
        tintTask?.cancel(); tintTask = nil
        NSLog("AS lock: restore original wallpaper for lock screen")
        TintLog.write("restoreForLock: restoring original wallpaper")
        tint.restoreIfNeeded()
        TintLog.write("restoreForLock done: configTinted=\(tint.currentIsTinted()) active=\(tint.active)")
    }

    /// 当前会话是否处于锁屏状态(以系统会话状态为准, 避免通知漏发或延迟导致误判)
    private func sessionIsLocked() -> Bool {
        guard let d = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        if let b = d["CGSSessionScreenIsLocked"] as? Bool { return b }
        if let n = d["CGSSessionScreenIsLocked"] as? NSNumber { return n.boolValue }
        return false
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

    /// 唤醒/解锁后的强制重设: 不因 Index.plist 看起来正常就跳过, 真正重新调用系统接口设置一次
    private func scheduleForcedTintSync(_ delays: [Double], restyle: Bool = false) {
        repairGeneration += 1
        let gen = repairGeneration
        repairTask?.cancel()
        guard !delays.isEmpty else { return }
        TintLog.write("scheduleForcedTintSync delays=\(delays) restyle=\(restyle) gen=\(gen)")
        repairTask = Task { @MainActor [weak self] in
            var restyledFirst = false
            var restyledLater = false
            for delay in delays {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled, let self, self.repairGeneration == gen else { return }
                let applied = self.forceTintSync()
                guard applied, restyle else { continue }
                // 壁纸设置是异步生效的, 稍等片刻再触发菜单栏重算。
                // 第一次成功后触发一次; 之后在较晚的重试(>=4 秒)成功后再补一次, 防止第一次发生时系统还没真正显示桌面
                if !restyledFirst {
                    restyledFirst = true
                    self.lastRestyleOK = false
                    self.scheduleMenuBarRestyle(after: 0.8)
                } else if !restyledLater, delay >= 4.0, !self.lastRestyleOK {
                    restyledLater = true
                    self.scheduleMenuBarRestyle(after: 0.8)
                }
            }
        }
    }

    @discardableResult
    private func forceTintSync() -> Bool {
        guard core != nil, !shuttingDown else { return false }
        guard tintMenuBar, shown == .desktop else {
            TintLog.write("forceTintSync skip: tintMenuBar=\(tintMenuBar) shown=\(String(describing: shown))")
            if tint.needsRestore { tint.restoreIfNeeded() }
            return false
        }
        guard !sessionIsLocked() else {
            TintLog.write("forceTintSync skip: session still locked")
            return false
        }
        lastApplyAt = .distantPast
        return applyDarkWallpaper(force: true)
    }

    @discardableResult
    private func applyDarkWallpaper(force: Bool = false) -> Bool {
        let now = Date()
        // 同一轮修复里短时间内不反复重写壁纸, 留给定时检查按节拍重试
        if !force && now.timeIntervalSince(lastApplyAt) < 1.2 { return false }
        lastApplyAt = now
        let ok = tint.apply(colors: Array(repeating: Color(red: 0.016, green: 0.02, blue: 0.027), count: 9), darken: 0)
        TintLog.write("applyDarkWallpaper force=\(force) ok=\(ok) front=\(NSWorkspace.shared.frontmostApplication?.localizedName ?? "nil")")
        return ok
    }

    /// 确保桌面层时壁纸处于深色染色状态; 系统因锁屏/解锁、切换 Space 还原过壁纸时重新补回
    private func ensureDesktopTint() {
        guard tintMenuBar, shown == .desktop else { return }
        if tint.isHealthy() { return }
        TintLog.write("ensureDesktopTint: unhealthy active=\(tint.active) configTinted=\(tint.currentIsTinted()) -> re-apply")
        let ok = applyDarkWallpaper()
        // 补染后同样需要让系统重算菜单栏样式(系统偶尔会保留旧壁纸对应的浅色菜单栏);
        // 启动瞬间不做, 避免刚打开应用就切换一次前台应用
        if ok, Date().timeIntervalSince(startedAt) > 4 { scheduleMenuBarRestyle(after: 0.8) }
    }

    func syncTint() {
        guard core != nil, !shuttingDown else { return }
        if tintMenuBar, shown == .desktop {
            // 锁屏期间还原原壁纸供锁屏界面显示; 解锁后由强制重设与定时检查自动换回深色
            if sessionIsLocked() { restoreForLock(); return }
            ensureDesktopTint()
        } else if tint.needsRestore {
            tint.restoreIfNeeded()
        }
    }

    /// 系统改了壁纸后, 菜单栏有时不会立刻按新壁纸重新计算样式(仍沿用旧壁纸的浅色/深色文字与底色),
    /// 直到前台应用发生变化才刷新。这里在解锁/唤醒补设壁纸后短暂切一次前台应用再切回, 触发系统重算菜单栏。
    private func scheduleMenuBarRestyle(after delay: Double) {
        guard tintMenuBar, shown == .desktop else { return }
        restyleTask?.cancel()
        restyleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self, !self.shuttingDown, self.shown == .desktop, self.tintMenuBar else { return }
            self.restyleMenuBar()
        }
    }

    private func restyleMenuBar() {
        guard !restyling else { TintLog.write("restyle skipped: already running"); return }
        guard let ws = NSWorkspace.shared.frontmostApplication else { TintLog.write("restyle skipped: no frontmost"); return }
        let prevPID = ws.processIdentifier
        // 前台是全屏应用/覆盖全屏的窗口时菜单栏本身不可见, 不要激活别的应用导致切 Space
        if foregroundAppIsFullScreen(pid: prevPID) {
            TintLog.write("restyle skipped: front app \(ws.localizedName ?? "?") is fullscreen")
            return
        }
        let candidates = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.processIdentifier != prevPID && $0.bundleIdentifier != Bundle.main.bundleIdentifier
        }
        // 优先找没有可见窗口的应用(避免把用户的其他窗口临时翻到最前)或访达
        var visiblePIDs = Set<pid_t>()
        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for info in list {
                if let owner = info[kCGWindowOwnerPID as String] as? pid_t, let layer = info[kCGWindowLayer as String] as? Int, layer == 0 {
                    visiblePIDs.insert(owner)
                }
            }
        }
        let noWindow = candidates.filter { !visiblePIDs.contains($0.processIdentifier) }
        guard let alt = noWindow.first(where: { $0.bundleIdentifier == "com.apple.finder" })
                ?? noWindow.first
                ?? candidates.first(where: { $0.bundleIdentifier == "com.apple.finder" })
                ?? candidates.first else {
            TintLog.write("restyle skipped: no alternate regular app")
            return
        }
        restyling = true
        TintLog.write("restyle begin front=\(ws.localizedName ?? "?") alt=\(alt.localizedName ?? "?")")
        alt.activate(options: [])
        Task { @MainActor [weak self] in
            // 等前台真正切换过去(最多 0.6 秒), 再做下一次切换
            let deadline = Date().addingTimeInterval(0.6)
            while Date() < deadline, NSWorkspace.shared.frontmostApplication?.processIdentifier == prevPID {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            let switched = NSWorkspace.shared.frontmostApplication?.processIdentifier != prevPID
            // 短暂停留让系统用“前台应用变化”事件重算菜单栏外观
            try? await Task.sleep(nanoseconds: 120_000_000)
            if let prev = NSWorkspace.shared.runningApplications.first(where: { $0.processIdentifier == prevPID }) {
                prev.activate(options: [])
            }
            let backDeadline = Date().addingTimeInterval(0.8)
            while Date() < backDeadline, NSWorkspace.shared.frontmostApplication?.processIdentifier != prevPID {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            let back = NSWorkspace.shared.frontmostApplication?.processIdentifier == prevPID
            TintLog.write("restyle done switched=\(switched) back=\(back) front=\(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")")
            self?.lastRestyleOK = switched && back
            self?.restyling = false
        }
    }

    /// 当前前台应用是否有一个铺满整个屏幕的普通窗口(全屏应用/全屏视频), 用于避免误切 Space
    private func foregroundAppIsFullScreen(pid: pid_t) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return false }
        let screens = NSScreen.screens
        for info in list {
            guard let owner = info[kCGWindowOwnerPID as String] as? pid_t, owner == pid,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let w = bounds["Width"] as? CGFloat, let h = bounds["Height"] as? CGFloat else { continue }
            if screens.contains(where: { w >= $0.frame.width * 0.98 && h >= $0.frame.height * 0.985 }) { return true }
        }
        return false
    }

    /// 菜单里改了模式后调用
    func modeChanged() { dismissed = false; evaluate() }

    func evaluate() {
        guard let core, !shuttingDown else { return }
        let m = core.model.music
        let playing = m.playing, running = m.musicRunning
        defer { wasPlaying = playing }
        // 恢复播放或平台退出时收起暂停时的桌面播放画面
        if playing || !running { core.model.showPausedCard = false }
        // 播放期间预先创建迷你条面板, 暂停时直接淡入/气泡弹出, 不再临时创建 SwiftUI 视图导致卡顿
        if playing { mini.warm(music: m) }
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
                show(.desktop)
                if m.track != nil {
                    if core.model.showPausedCard { mini.hide() }
                    else { showMini(music: m, screen: controls.currentScreen) }
                } else {
                    core.model.showPausedCard = false
                    mini.hide()
                }
            } else {
                // 关闭平台后: 还原壁纸, 左上角气泡弹出迷你条
                hide()   // 也包含刚从全屏盖住退出、仍保留的窗口
                showMini(music: m, screen: controls.currentScreen)
            }
        case .overlay:
            if !playing { dismissed = false }
            if playing && !wasPlaying && !dismissed {
                mini.hide()
                show(.overlay)
            } else if playing {
                if shown == .desktop { hide() }
                if shown != .overlay && dismissed { mini.hide() }
            } else if m.musicRunning, m.track != nil {
                // 暂停/停止但平台仍在运行且有曲目: 关闭全屏后回到专辑封面墙(桌面层) + 左上角迷你条
                show(.desktop)
                showMini(music: m, screen: controls.currentScreen)
            } else if m.track != nil {
                if shown == .desktop { hide() }
                showMini(music: m, screen: controls.currentScreen)
            } else {
                if shown == .desktop { hide() }
                mini.hide()
            }
        }
    }

    /// 只在有曲目信息时显示左上角迷你条; 没有曲目则不出现
    private func showMini(music: MusicBridge, screen: NSScreen?) {
        guard music.track != nil else { mini.hide(); return }
        mini.show(music: music, screen: screen) { [weak self] in
            self?.openPausedCard()
        }
    }

    /// 点击暂停时的左上角悬浮条: 不再平移, 也不进全屏, 而是直接在桌面层显示暂停中的播放画面
    /// (封面/歌词/桌面控制条); 用户可以继续播放、切歌, 或点控制条上的 × 收起回到专辑封面墙
    private func openPausedCard() {
        guard let core else { return }
        let m = core.model.music
        guard m.track != nil else { return }
        mini.hide()
        dismissed = false
        core.model.showPausedCard = true
        if shown != .desktop { show(.desktop) }
    }

    /// 收起暂停时的桌面播放画面, 回到封面墙并重新显示左上角迷你条
    private func closePausedCard() {
        guard let core else { return }
        core.model.showPausedCard = false
        let m = core.model.music
        if !m.playing, m.track != nil { showMini(music: m, screen: controls.currentScreen) }
    }

    func showOverlayNow() { show(.overlay) }

    private func checkIdle() {
        let locked = sessionIsLocked()
        if locked != lastLockedState {
            lastLockedState = locked
            TintLog.write("poll: session locked=\(locked) shown=\(String(describing: shown)) configTinted=\(tint.currentIsTinted()) active=\(tint.active)")
        }
        // 兜底: 每 2 秒检查壁纸状态, 不依赖锁屏/唤醒通知是否送达;
        // 覆盖锁屏几分钟到十几分钟后解锁、锁屏通知漏发(定时还原原壁纸)、系统重载壁纸、新建 Space、切换桌面等情况
        if locked {
            if tint.needsRestore { restoreForLock() }
            // 锁屏期间不要触发自动全屏: 否则长时间锁屏(超过自动全屏分钟数)后解锁会直接进入全屏盖住而不是桌面层
            return
        }
        if shown == .desktop, tintMenuBar {
            syncTint()
        }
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
        if s == .overlay { endOverlaySession() }
        shown = .none
        closeWindows()
        show(s)
    }

    private func closeWindows(duration: TimeInterval = 0.8) {
        let old = windows.map { $0.window }
        windows = []
        windowKind = .none
        controls.detach()
        guard !old.isEmpty else { return }
        NSAnimationContext.runAnimationGroup({ c in c.duration = duration; old.forEach { $0.animator().alphaValue = 0 } },
                                             completionHandler: { old.forEach { $0.orderOut(nil) } })
    }

    private func hide() {
        guard shown != .none || !windows.isEmpty else { return }
        if shown == .overlay || windowKind == .overlay { endOverlaySession() }
        closeWindows(); shown = .none
        removeMonitors()
        syncTint()
    }

    private func level(for kind: Shown) -> NSWindow.Level {
        kind == .desktop
            ? NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 1)
            : .screenSaver
    }

    private func insets(for screen: NSScreen) -> EdgeInsets {
        let f = screen.frame, vf = screen.visibleFrame
        return EdgeInsets(top: f.maxY - vf.maxY, leading: vf.minX - f.minX, bottom: vf.minY - f.minY, trailing: f.maxX - vf.maxX)
    }

    /// 只清理全屏盖住会话相关(光标/临时键盘监听/关闭按钮), 不动窗口
    private func endOverlaySession() {
        cursorTimer?.invalidate(); cursorTimer = nil
        if cursorHidden { NSCursor.unhide(); cursorHidden = false }
        overlayUI.hideClose()
        removeMonitors()
    }

    /// 在已有窗口上原地切换 桌面层 ↔ 全屏盖住: 不重建 NSHostingView / 封面墙图层, 滚动动画保持连续, 避免切换瞬间卡顿
    private func retargetWindows(to kind: Shown) {
        let overlay = kind == .overlay
        let lvl = level(for: kind)
        let newKind: SurfaceKind = overlay ? .overlay : .desktop
        for item in windows {
            if item.window.level != lvl { item.window.level = lvl }
            item.window.ignoresMouseEvents = !overlay
            item.window.onEscape = overlay ? { [weak self] in Task { @MainActor in self?.dismissOverlay() } } : nil
            // 恢复桌面层时重新挂上控制条位置回调(全屏时不需要)
            item.surface.onControlsFrame = overlay ? nil : { [weak self] f in self?.controls.update(f) }
            let newInsets = overlay ? EdgeInsets() : insets(for: item.screen)
            if item.surface.insets != newInsets { item.surface.insets = newInsets }
            if item.surface.kind != newKind { item.surface.kind = newKind }
        }
    }

    private func show(_ kind: Shown) {
        guard let core, kind != .none, shown != kind else { return }

        // 只有两边都显示封面墙(未运行/无曲目)时才原地复用窗口, 让封面墙不重建也不重新开始滚动;
        // 播放音乐时仍走下面的重建+淡入淡出过渡, 保留全屏进出的渐隐渐显效果
        let m = core.model.music
        let bothCoverWall = !(m.musicRunning && m.track != nil)
        if !windows.isEmpty, windowKind != .none, windowKind != kind, bothCoverWall {
            let toOverlay = kind == .overlay
            if windowKind == .overlay { endOverlaySession() } else { removeMonitors() }
            shown = kind
            windowKind = kind
            if toOverlay {
                controls.detach()
                retargetWindows(to: .overlay)
                NSLog("AS display retarget overlay windows=\(windows.count)")
                beginOverlay()
            } else {
                controls.detach()
                syncTint()
                controls.onFullscreen = { [weak self] in self?.showOverlayNow() }
                controls.onClose = { [weak self] in self?.closePausedCard() }
                if let s = NSScreen.main ?? NSScreen.screens.first { controls.attach(core: core, screen: s) }
                retargetWindows(to: .desktop)
                NSLog("AS display retarget desktop windows=\(windows.count)")
            }
            return
        }

        if kind == .overlay { core.model.showPausedCard = false }
        if shown == .overlay { endOverlaySession() }
        closeWindows(); removeMonitors()
        shown = kind
        windowKind = kind
        let lvl = level(for: kind)
        for screen in NSScreen.screens {
            let w = SaverWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false, screen: screen)
            w.level = lvl
            w.isOpaque = true
            w.backgroundColor = .black
            w.hasShadow = false
            w.isReleasedWhenClosed = false
            w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
            w.ignoresMouseEvents = (kind == .desktop)
            if kind == .overlay {
                w.onEscape = { [weak self] in Task { @MainActor in self?.dismissOverlay() } }
            }
            let isOverlay = kind == .overlay
            let surf = WindowSurface(kind: isOverlay ? .overlay : .desktop,
                                     insets: isOverlay ? EdgeInsets() : insets(for: screen),
                                     onControlsFrame: isOverlay ? nil : { [weak self] f in self?.controls.update(f) })
            let host = NSHostingView(rootView: DisplayRootView(model: core.model, music: core.model.music, wall: core.wall,
                                                               surface: surf, overlayUI: overlayUI,
                                                               onClose: { [weak self] in self?.dismissOverlay() }))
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
            windows.append(DisplayWindow(window: w, surface: surf, screen: screen))
        }
        if kind == .desktop {
            syncTint()
            controls.onFullscreen = { [weak self] in self?.showOverlayNow() }
            controls.onClose = { [weak self] in self?.closePausedCard() }
            if let s = NSScreen.main ?? NSScreen.screens.first { controls.attach(core: core, screen: s) }
        }
        NSLog("AS display show \(kind) windows=\(windows.count) level=\(lvl.rawValue) frames=\(windows.map { $0.window.frame }) screens=\(NSScreen.screens.map { $0.frame })")
        TintLog.write("display show \(kind) windows=\(windows.count)")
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
        if let key = NSApp.keyWindow, windows.contains(where: { $0.window === key }) { return }
        NSApp.activate(ignoringOtherApps: true)
        let mouse = NSEvent.mouseLocation
        let target = windows.first { $0.window.frame.contains(mouse) }?.window ?? windows.first?.window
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
        dismissed = true
        endOverlaySession()
        shown = .none
        // 窗口暂不关闭: 如果退出全屏后仍是桌面层显示, evaluate 会原地复用同一批窗口(封面墙滚动不中断)
        evaluate()
        if shown == .none, !windows.isEmpty {
            closeWindows()
            syncTint()
        }
    }

    private func removeMonitors() {
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors = []
        escapeTimer?.invalidate()
        escapeTimer = nil
    }
}

/// 桌面层 / 全屏盖住窗口的根视图: 通过 WindowSurface 原地切换呈现方式, 保留 RootView(以及封面墙 NSView)的身份
struct DisplayRootView: View {
    @ObservedObject var model: Model
    @ObservedObject var music: MusicBridge
    @ObservedObject var wall: WallModel
    @ObservedObject var surface: WindowSurface
    @ObservedObject var overlayUI: OverlayUIState
    var onClose: () -> Void

    var body: some View {
        ZStack(alignment: .topLeading) {
            RootView(model: model, music: music, wall: wall, surface: surface)
            if surface.kind == .overlay {
                OverlayCloseButton(state: overlayUI, action: onClose)
            }
        }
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
