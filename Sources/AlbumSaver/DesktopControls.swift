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
    private weak var screen: NSScreen?
    private var globalMon: Any?
    private var localMon: Any?
    private var timer: Timer?
    private var enterTime: Date?
    private var active = false
    private let state = ControlState()
    private let restAlpha: CGFloat = 0.38
    private var lastFrame: CGRect?
    var onFullscreen: () -> Void = {}
    /// 当前(或最后一次)控制条在屏幕里的位置与所在屏幕(用于关闭/暂停 Music 后把进度条滑到左上角)
    var currentFrame: CGRect? { (panel?.isVisible == true ? panel?.frame : nil) ?? lastFrame }
    var currentScreen: NSScreen? { screen }

    func attach(core: Core, screen: NSScreen) {
        detach()
        self.screen = screen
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
                                                               onFullscreen: { [weak self] in self?.onFullscreen() }))
        host.frame = CGRect(origin: .zero, size: Self.designSize)
        p.contentView = host
        panel = p
        let h: (NSEvent) -> Void = { [weak self] _ in Task { @MainActor in self?.tick() } }
        globalMon = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved], handler: h)
        localMon = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { e in h(e); return e }
        timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    func detach() {
        if let g = globalMon { NSEvent.removeMonitor(g) }
        if let l = localMon { NSEvent.removeMonitor(l) }
        globalMon = nil; localMon = nil
        timer?.invalidate(); timer = nil
        panel?.orderOut(nil); panel = nil
        active = false; enterTime = nil
    }

    /// 由画面报告歌名右侧占位区在屏幕里的位置(左上角原点); nil 表示当前不显示歌名(封面墙)
    func update(_ f: CGRect?) {
        guard let p = panel, let screen else { return }
        guard let f, f.width > 10 else { p.orderOut(nil); active = false; return }
        let r = NSRect(x: screen.frame.minX + f.minX, y: screen.frame.maxY - f.maxY, width: f.width, height: f.height)
        lastFrame = r
        if p.frame != r { p.setFrame(r, display: true) }
        state.scale = f.width / Self.designSize.width
        if !p.isVisible { p.alphaValue = 0; p.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { c in c.duration = 1.2; p.animator().alphaValue = active ? 1 : restAlpha } }
    }

    private func inside(_ margin: CGFloat) -> Bool {
        guard let p = panel, p.isVisible else { return false }
        return p.frame.insetBy(dx: -margin, dy: -margin).contains(NSEvent.mouseLocation)
    }

    private func tick() {
        guard let p = panel, p.isVisible else { return }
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
    @State private var dragProgress: Double?
    private func fmt(_ s: Double) -> String { let t = Int(max(0, s)); return String(format: "%d:%02d", t / 60, t % 60) }

    var body: some View {
        let size = DesktopControls.designSize
        VStack(spacing: 8) {
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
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
                HStack { Spacer(); Button { onFullscreen() } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                    .font(.system(size: 16)).help("全屏") }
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
