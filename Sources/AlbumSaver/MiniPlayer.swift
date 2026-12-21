import SwiftUI
import AppKit
import QuartzCore

enum MiniPlaybackAction {
    case previous, playPause, next
}

@MainActor
final class MiniPlayerState: ObservableObject {
    @Published var expanded = false
}

/// 关闭 Music 后留在桌面左上角的迷你条:
/// 平时半透明贴在角落, 鼠标悬停变清晰, 点击展开成小播放器卡片;
/// 点播放/上一首/下一首时向原控制条位置滑回并交给 Display 恢复完整画面。
@MainActor
final class MiniPlayerController {
    private var panel: NSPanel?
    private let state = MiniPlayerState()
    private weak var music: MusicBridge?
    private weak var screen: NSScreen?
    private var globalMon: Any?
    private var localMon: Any?
    private var timer: Timer?
    private var enterTime: Date?
    private var leaveTime: Date?
    private var visible = false
    private var revealed = false
    private var returning = false
    private var onAction: ((MiniPlaybackAction) -> Void)?

    private let collapsedSize = CGSize(width: 210, height: 46)
    private let expandedSize = CGSize(width: 332, height: 440)
    private let restAlpha: CGFloat = 0.46

    private var topY: CGFloat { (screen?.frame.maxY ?? 900) - 92 }
    private var leftX: CGFloat { (screen?.frame.minX ?? 0) + 14 }
    private var restFrame: CGRect {
        CGRect(x: leftX, y: topY - collapsedSize.height, width: collapsedSize.width, height: collapsedSize.height)
    }
    private var revealFrame: CGRect { restFrame.offsetBy(dx: 8, dy: 0) }
    private var expandedFrame: CGRect {
        CGRect(x: leftX, y: topY - expandedSize.height, width: expandedSize.width, height: expandedSize.height)
    }
    /// 原桌面控制条位置(用于点击操作后滑回原位)
    private var originFrame: CGRect = .zero

    func show(music: MusicBridge, from: CGRect?, screen: NSScreen? = nil, onAction: @escaping (MiniPlaybackAction) -> Void) {
        self.music = music
        self.onAction = onAction
        let scr = screen ?? NSScreen.main ?? NSScreen.screens.first
        guard let scr else { return }
        self.screen = scr
        ensurePanel(music: music)
        guard let p = panel else { return }
        if visible { return }
        NSLog("AS mini show from=\(from.map { "\($0)" } ?? "nil")")
        if let from, from.width > 20, from.height > 20 {
            originFrame = from
        } else if originFrame == .zero {
            originFrame = CGRect(x: scr.frame.midX - 260, y: scr.frame.midY - 60, width: 520, height: 120)
        }
        let wasVisible = visible
        visible = true
        returning = false
        state.expanded = false
        revealed = false
        enterTime = nil; leaveTime = nil
        p.ignoresMouseEvents = true
        let target = restFrame
        if !wasVisible || !p.isVisible {
            // 从原控制条位置出现, 快速滑到左上角
            let start = CGRect(x: originFrame.midX - collapsedSize.width / 2,
                               y: originFrame.midY - collapsedSize.height / 2,
                               width: collapsedSize.width, height: collapsedSize.height)
            p.setFrame(start, display: true)
            p.alphaValue = 0.9
            p.orderFrontRegardless()
        }
        startMonitoring()
        NSAnimationContext.runAnimationGroup { c in
            c.duration = wasVisible ? 0.25 : 0.5
            c.timingFunction = CAMediaTimingFunction(name: .easeOut)
            p.animator().setFrame(target, display: true)
            p.animator().alphaValue = restAlpha
        }
    }

    /// 完整画面恢复或切换模式时调用: 立即收起(若正在滑回原位, 让动画播完)
    func hide() {
        guard visible, !returning else { return }
        NSLog("AS mini hide")
        finishHide()
    }

    /// 退出 App 时调用
    func detach() {
        finishHide()
        panel?.orderOut(nil)
        panel = nil
        music = nil
        onAction = nil
    }

    private func ensurePanel(music: MusicBridge) {
        guard panel == nil else { return }
        let p = NSPanel(contentRect: restFrame, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 6)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        p.ignoresMouseEvents = true
        p.becomesKeyOnlyIfNeeded = true
        let host = NSHostingView(rootView: MiniPlayerView(
            music: music, state: state,
            onExpand: { [weak self] in self?.expand() },
            onClose: { [weak self] in self?.collapse() },
            onAction: { [weak self] action in self?.handleAction(action) }
        ))
        host.frame = CGRect(origin: .zero, size: collapsedSize)
        host.autoresizingMask = [.width, .height]
        p.contentView = host
        panel = p
    }

    private func startMonitoring() {
        stopMonitoring()
        let h: (NSEvent) -> Void = { [weak self] _ in Task { @MainActor in self?.tick() } }
        globalMon = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved], handler: h)
        localMon = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { e in h(e); return e }
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func stopMonitoring() {
        if let g = globalMon { NSEvent.removeMonitor(g) }
        if let l = localMon { NSEvent.removeMonitor(l) }
        globalMon = nil; localMon = nil
        timer?.invalidate(); timer = nil
    }

    private func tick() {
        guard let p = panel, visible, !state.expanded else { return }
        let mouse = NSEvent.mouseLocation
        if !revealed {
            if p.frame.insetBy(dx: -6, dy: -6).contains(mouse) {
                if enterTime == nil { enterTime = Date() }
                if Date().timeIntervalSince(enterTime!) > 0.12 { reveal(true) }
            } else {
                enterTime = nil
            }
        } else {
            if p.frame.insetBy(dx: -4, dy: -4).contains(mouse) {
                leaveTime = nil
            } else {
                if leaveTime == nil { leaveTime = Date() }
                if Date().timeIntervalSince(leaveTime!) > 0.6 { reveal(false) }
            }
        }
    }

    private func reveal(_ on: Bool) {
        guard let p = panel, revealed != on else { return }
        revealed = on
        enterTime = nil; leaveTime = nil
        p.ignoresMouseEvents = !on
        NSAnimationContext.runAnimationGroup { c in
            c.duration = on ? 0.18 : 0.35
            c.timingFunction = CAMediaTimingFunction(name: .easeOut)
            p.animator().setFrame(on ? revealFrame : restFrame, display: true)
            p.animator().alphaValue = on ? 1 : restAlpha
        }
    }

    private func expand() {
        guard let p = panel, visible, !state.expanded else { return }
        state.expanded = true
        revealed = true
        enterTime = nil; leaveTime = nil
        p.ignoresMouseEvents = false
        NSAnimationContext.runAnimationGroup { c in
            c.duration = 0.28
            c.timingFunction = CAMediaTimingFunction(name: .easeOut)
            p.animator().setFrame(expandedFrame, display: true)
            p.animator().alphaValue = 1
        }
    }

    private func collapse() {
        guard let p = panel, state.expanded else { return }
        state.expanded = false
        leaveTime = nil
        NSAnimationContext.runAnimationGroup { c in
            c.duration = 0.24
            c.timingFunction = CAMediaTimingFunction(name: .easeOut)
            p.animator().setFrame(revealFrame, display: true)
            p.animator().alphaValue = 1
        }
    }

    private func handleAction(_ action: MiniPlaybackAction) {
        NSLog("AS mini action \(action)")
        onAction?(action)
        slideBackAndHide()
    }

    /// 点击播放/上一首/下一首后: 收起成小条并滑回原控制条位置, 同时交给 Display 恢复完整画面
    private func slideBackAndHide() {
        guard let p = panel, visible else { return }
        returning = true
        state.expanded = false
        revealed = true
        enterTime = nil; leaveTime = nil
        p.ignoresMouseEvents = true
        stopMonitoring()
        let target = CGRect(x: originFrame.midX - collapsedSize.width / 2,
                            y: originFrame.midY - collapsedSize.height / 2,
                            width: collapsedSize.width, height: collapsedSize.height)
        NSAnimationContext.runAnimationGroup({ c in
            c.duration = 0.42
            c.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            p.animator().setFrame(target, display: true)
            p.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor in self?.finishHide() }
        })
    }

    private func finishHide() {
        stopMonitoring()
        panel?.orderOut(nil)
        visible = false
        revealed = false
        returning = false
        state.expanded = false
        enterTime = nil; leaveTime = nil
    }
}

struct MiniPlayerView: View {
    @ObservedObject var music: MusicBridge
    @ObservedObject var state: MiniPlayerState
    var onExpand: () -> Void
    var onClose: () -> Void
    var onAction: (MiniPlaybackAction) -> Void

    var body: some View {
        ZStack(alignment: .topLeading) {
            if state.expanded {
                MiniPopupView(music: music, onAction: onAction, onClose: onClose)
                    .transition(.opacity)
            } else {
                Button(action: onExpand) { MiniPillView(music: music) }
                    .buttonStyle(.plain)
                    .help("点击展开播放器")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .animation(.easeOut(duration: 0.2), value: state.expanded)
    }
}

private struct MiniPillView: View {
    @ObservedObject var music: MusicBridge

    var body: some View {
        let dur = max(music.track?.duration ?? 1, 1)
        let pos = min(dur, max(0, music.position))
        let frac = dur > 0 ? pos / dur : 0
        HStack(spacing: 10) {
            ZStack {
                Circle().fill(.white.opacity(0.14)).frame(width: 28, height: 28)
                Image(systemName: music.playing ? "pause.fill" : "music.note")
                    .font(.system(size: 12, weight: .semibold))
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(music.track?.name ?? "Music")
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.2))
                        Capsule().fill(.white.opacity(0.85))
                            .frame(width: max(2, g.size.width * CGFloat(frac)))
                    }
                }
                .frame(height: 3)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .frame(width: 210, height: 46)
        .background(RoundedRectangle(cornerRadius: 14).fill(.black.opacity(0.62)))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(.white.opacity(0.16), lineWidth: 1))
        .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
    }
}

private struct MiniPopupView: View {
    @ObservedObject var music: MusicBridge
    var onAction: (MiniPlaybackAction) -> Void
    var onClose: () -> Void

    private func fmt(_ s: Double) -> String {
        let t = Int(max(0, s)); return String(format: "%d:%02d", t / 60, t % 60)
    }

    var body: some View {
        let dur = max(music.track?.duration ?? 1, 1)
        let pos = min(dur, max(0, music.position))
        let frac = dur > 0 ? pos / dur : 0
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("音乐").font(.system(size: 12, weight: .semibold)).foregroundStyle(.white.opacity(0.65))
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(.white.opacity(0.12)))
                }
                .buttonStyle(.plain)
            }
            ZStack {
                RoundedRectangle(cornerRadius: 16).fill(.white.opacity(0.08))
                if let img = music.artwork {
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 168, height: 168)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                } else {
                    Image(systemName: "music.note")
                        .font(.system(size: 44))
                        .foregroundStyle(.white.opacity(0.4))
                }
            }
            .frame(width: 168, height: 168)
            .shadow(color: .black.opacity(0.4), radius: 16, y: 8)
            .frame(maxWidth: .infinity)
            VStack(spacing: 4) {
                Text(music.track?.name ?? "未在播放")
                    .font(.system(size: 17, weight: .bold))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                Text(music.track?.artist ?? "")
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            VStack(spacing: 4) {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.2))
                        Capsule().fill(.white.opacity(0.9))
                            .frame(width: max(3, g.size.width * CGFloat(frac)))
                    }
                }
                .frame(height: 5)
                HStack {
                    Text(fmt(pos)); Spacer(); Text("-" + fmt(dur - pos))
                }
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.white.opacity(0.55))
            }
            HStack(spacing: 34) {
                Spacer()
                Button { onAction(.previous) } label: { Image(systemName: "backward.fill") }
                    .font(.system(size: 22))
                Button { onAction(.playPause) } label: {
                    Image(systemName: music.playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 26))
                        .frame(width: 54, height: 54)
                        .background(Circle().fill(.white.opacity(0.16)))
                }
                Button { onAction(.next) } label: { Image(systemName: "forward.fill") }
                    .font(.system(size: 22))
                Spacer()
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            Spacer(minLength: 0)
        }
        .padding(18)
        .frame(width: 332, height: 440, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 20).fill(Color(red: 0.09, green: 0.10, blue: 0.13).opacity(0.95)))
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(.white.opacity(0.14), lineWidth: 1))
        .shadow(color: .black.opacity(0.45), radius: 18, y: 8)
        .foregroundStyle(.white)
    }
}
