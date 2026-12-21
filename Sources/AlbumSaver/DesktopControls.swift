import SwiftUI
import AppKit

final class ControlPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class ControlState: ObservableObject {
    var lastInside = Date()
    @Published var interacting = false
    @Published var scale: CGFloat = 1
}

/// 桌面层控制条: 紧贴歌名右侧, 平时半透明且鼠标穿透, 光标停在上面时渐变为不透明并可点击
@MainActor
final class DesktopControls {
    static let designSize = CGSize(width: 520, height: 118)
    private var panel: ControlPanel?
    private weak var core: Core?
    private weak var screen: NSScreen?
    private var timer: Timer?
    private var enterTime: Date?
    private var active = false
    private var shown = false
    private let state = ControlState()
    private let restAlpha: CGFloat = 0.38
    private var lastFrame: CGRect?
    /// 歌词出现/消失时画面整体平移(centerStage): 控制条面板自己按同样的时长和缓动做位移动画
    private var shiftingUntil: Date?
    private var latestReportedFrame: CGRect?
    var onFullscreen: () -> Void = {}
    var onClose: () -> Void = {}
    /// 当前(或最后一次)控制条在屏幕里的位置与所在屏幕(用于关闭/暂停 Music 后把进度条滑到左上角)
    var currentFrame: CGRect? { (shown ? panel?.frame : nil) ?? lastFrame }
    var currentScreen: NSScreen? { screen }

    func attach(core: Core, screen: NSScreen) {
        teardown()
        self.core = core
        self.screen = screen
    }

    func detach() {
        teardown()
        core = nil
    }

    /// 移除当前面板: 已显示时平滑淡出再 orderOut, 避免切换画面时控制条瞬间消失
    private func teardown() {
        timer?.invalidate(); timer = nil
        active = false; shown = false; enterTime = nil
        shiftingUntil = nil
        latestReportedFrame = nil
        state.interacting = false
        guard let p = panel else { return }
        panel = nil
        p.ignoresMouseEvents = true
        fadeOut(p)
    }

    private func fadeOut(_ p: NSPanel, duration: TimeInterval = 0.32) {
        guard p.isVisible, duration > 0 else { p.orderOut(nil); return }
        NSAnimationContext.runAnimationGroup({ c in
            c.duration = duration
            c.timingFunction = CAMediaTimingFunction(name: .easeOut)
            p.animator().alphaValue = 0
        }, completionHandler: {
            p.orderOut(nil)
        })
    }

    private func makePanel(core: Core) -> ControlPanel {
        let p = ControlPanel(contentRect: NSRect(origin: .zero, size: Self.designSize),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 5)
        p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = false
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        p.ignoresMouseEvents = true
        p.alphaValue = 0
        p.becomesKeyOnlyIfNeeded = true
        let host = NSHostingView(rootView: CompactControlsView(music: core.model.music, state: state,
                                                               onFullscreen: { [weak self] in self?.onFullscreen() },
                                                               onClose: { [weak self] in self?.onClose() }))
        host.frame = CGRect(origin: .zero, size: Self.designSize)
        host.wantsLayer = true
        p.contentView = host
        p.contentView?.wantsLayer = true
        p.contentView?.layer?.masksToBounds = false
        panel = p
        return p
    }

    /// 与 NowPlayingView 的 centerStage 平移动画严格同步: 不再用 AppKit 的窗口逐帧动画(会慢几帧),
    /// 而是把窗口直接定位到终点、让内容层用和 SwiftUI 相同的 Core Animation 曲线(0.8s easeInOut)从原位置滑过去,
    /// 两者在同一帧提交、同一个 GPU 合成时钟下运动, 封面/歌名/进度条/按钮作为一整块一起走。
    func animateCenterStage(_ centered: Bool) {
        guard let p = panel, shown, p.frame.width > 10 else { return }
        let scale = p.frame.width / Self.designSize.width
        let dx = (centered ? 290 : -290) * scale
        shiftingUntil = Date().addingTimeInterval(0.84)
        latestReportedFrame = nil
        guard let layer = p.contentView?.layer else { return }
        // 当前屏幕上实际显示的位置(动画进行中也能取到中间值), 保证连续反向切换也不跳
        let currentTx = ((layer.presentation() as? CALayer)?.value(forKeyPath: "transform.translation.x") as? CGFloat) ?? 0
        let target = p.frame.offsetBy(dx: dx, dy: 0)
        p.setFrame(target, display: false)
        layer.removeAnimation(forKey: "stageShift")
        let anim = CABasicAnimation(keyPath: "transform.translation.x")
        anim.fromValue = currentTx - dx
        anim.toValue = 0
        anim.duration = 0.8
        anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        anim.isRemovedOnCompletion = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = CATransform3DIdentity
        layer.add(anim, forKey: "stageShift")
        CATransaction.commit()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.84) { [weak self] in
            guard let self, let p = self.panel, self.shown else { return }
            self.shiftingUntil = nil
            // 正常情况下动画终点与 SwiftUI 画面对齐; 只有两者偏差明显时才用实际布局位置校正
            if let reported = self.latestReportedFrame, abs(reported.midX - p.frame.midX) > 8 {
                p.setFrame(reported, display: true)
            }
        }
    }

    /// 由画面报告歌名右侧占位区在屏幕里的位置(左上角原点); nil 表示当前不显示歌名(封面墙)
    func update(_ f: CGRect?) {
        guard let core, let screen else { return }
        guard let f, f.width > 10 else {
            hideAnimated()
            return
        }
        let p = panel ?? makePanel(core: core)
        let r = NSRect(x: screen.frame.minX + f.minX, y: screen.frame.maxY - f.maxY, width: f.width, height: f.height)
        state.scale = f.width / Self.designSize.width
        if let until = shiftingUntil, Date() < until {
            // 平移动画进行中: 忽略布局回调里的中间帧, 由上面的 NSAnimationContext 驱动, 完成后不再重复用中间帧改位置
            latestReportedFrame = r
            lastFrame = r
            return
        }
        shiftingUntil = nil
        let movedFar = lastFrame.map { abs($0.midX - r.midX) > 40 } ?? false
        lastFrame = r
        if p.frame != r {
            if shown, movedFar, p.alphaValue > 0.01 {
                // 兜底: 没有收到 centerStage 通知但画面帧位置大幅变化时, 控制条面板跟着平滑移动
                NSAnimationContext.runAnimationGroup { c in
                    c.duration = 0.8
                    c.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    p.animator().setFrame(r, display: true)
                }
            } else {
                p.setFrame(r, display: true)
            }
        }
        if !shown {
            shown = true
            active = false; enterTime = nil
            p.alphaValue = 0
            p.orderFrontRegardless()
            state.lastInside = Date()
            startTimer()
            NSAnimationContext.runAnimationGroup { c in c.duration = 1.2; p.animator().alphaValue = restAlpha }
        }
    }

    /// 暂停/切到封面墙时控制条随画面平滑淡出; 保留 lastFrame 供迷你条从原位置滑出
    private func hideAnimated() {
        guard shown || panel != nil else { return }
        timer?.invalidate(); timer = nil
        active = false; shown = false; enterTime = nil
        shiftingUntil = nil
        latestReportedFrame = nil
        state.interacting = false
        guard let p = panel else { return }
        panel = nil
        p.ignoresMouseEvents = true
        fadeOut(p)
    }

    private func startTimer() {
        timer?.invalidate()
        // 用轻量定时器查询鼠标位置(20Hz), 不再监听 mouseMoved 事件(鼠标移动时每秒上百个回调)
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func inside(_ margin: CGFloat) -> Bool {
        guard let p = panel, shown, p.isVisible else { return false }
        return p.frame.insetBy(dx: -margin, dy: -margin).contains(NSEvent.mouseLocation)
    }

    private func tick() {
        guard let p = panel, shown, p.isVisible else { return }
        if !active {
            if inside(4) {
                if enterTime == nil { enterTime = Date() }
                if Date().timeIntervalSince(enterTime!) > 0.2 { setActive(true) }
            } else { enterTime = nil }
        } else {
            if inside(10) || state.interacting { state.lastInside = Date() }
            else if Date().timeIntervalSince(state.lastInside) > 1.0 { setActive(false) }
        }
    }

    private func setActive(_ on: Bool) {
        guard let p = panel, active != on else { return }
        active = on; enterTime = nil; state.lastInside = Date()
        p.ignoresMouseEvents = !on     // 不悬停时穿透, 不挡桌面图标
        NSAnimationContext.runAnimationGroup { c in
            c.duration = on ? 0.45 : 0.8
            p.animator().alphaValue = on ? 1 : restAlpha
        }
    }
}

struct CompactControlsView: View {
    @ObservedObject var music: MusicBridge
    @ObservedObject var state: ControlState
    var onFullscreen: () -> Void
    var onClose: () -> Void = {}
    @State private var dragProgress: Double?
    private func fmt(_ s: Double) -> String { let t = Int(max(0, s)); return String(format: "%d:%02d", t / 60, t % 60) }

    var body: some View {
        let size = DesktopControls.designSize
        VStack(spacing: 8) {
            TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                let dur = max(music.track?.duration ?? 1, 1)
                let p = dragProgress ?? min(dur, music.position) / dur
                VStack(spacing: 2) {
                    ThinSlider(value: p, onChange: { dragProgress = $0; state.interacting = true },
                               onEnd: { music.seek(to: $0 * dur); dragProgress = nil; state.interacting = false })
                    HStack { Text(fmt(p * dur)); Spacer(); Text("-" + fmt(dur - p * dur)) }
                        .font(.system(size: 12).monospacedDigit()).opacity(0.6)
                }
            }
            ZStack {
                HStack(spacing: 28) {
                    Button { music.previous() } label: { Image(systemName: "backward.fill") }
                    Button { music.togglePlay() } label: { Image(systemName: music.playing ? "pause.fill" : "play.fill").frame(width: 30) }
                        .font(.system(size: 30))
                    Button { music.next() } label: { Image(systemName: "forward.fill") }
                }
                .font(.system(size: 22))
                HStack(spacing: 16) {
                    Spacer()
                    if !music.playing {
                        // 暂停时显示的桌面播放画面: 可以收起回到专辑封面墙
                        Button { onClose() } label: { Image(systemName: "xmark").font(.system(size: 15)) }
                            .help("收起，返回专辑封面墙")
                    }
                    Button { onFullscreen() } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                        .font(.system(size: 16)).help("全屏")
                }
            }
            .buttonStyle(.plain)
            HStack(spacing: 8) {
                Image(systemName: "speaker.fill").font(.system(size: 12)).opacity(0.7)
                ThinSlider(value: music.volume / 100,
                           onChange: { music.adjustingVolume = true; state.interacting = true; music.setVolume($0 * 100) },
                           onEnd: { music.setVolume($0 * 100); music.adjustingVolume = false; state.interacting = false })
                Image(systemName: "speaker.wave.3.fill").font(.system(size: 12)).opacity(0.7)
            }
        }
        .foregroundStyle(.white)
        .frame(width: size.width, height: size.height, alignment: .top)
        .scaleEffect(state.scale, anchor: .topLeading)
        .frame(width: size.width * state.scale, height: size.height * state.scale, alignment: .topLeading)
    }
}
