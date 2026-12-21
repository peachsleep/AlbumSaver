import SwiftUI
import AppKit
import QuartzCore

enum MiniPlaybackAction {
    case previous, playPause, next
}

/// 关闭/暂停 Music 后留在桌面左上角的迷你条:
/// 平时半透明贴在角落, 鼠标悬停变清晰, 点击展开成小播放器卡片;
/// 点播放/上一首/下一首时向原控制条位置滑回并交给 Display 恢复完整画面。
///
/// 性能要点: 迷你条(210x46)和卡片(332x440)是两个固定尺寸的窗口, 动画只改变窗口位置/透明度,
/// 不在动画过程中逐帧改窗口尺寸, 避免 SwiftUI 每帧重新布局和重画阴影; 悬停检测也不再用鼠标事件洪流。
@MainActor
final class MiniPlayerController {
    private var panel: NSPanel?
    private var cardPanel: NSPanel?
    private weak var music: MusicBridge?
    private weak var screen: NSScreen?
    private var timer: Timer?
    private var enterTime: Date?
    private var leaveTime: Date?
    private var visible = false
    private var expanded = false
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

    /// 预创建迷你条面板(不显示), 避免暂停那一刻才创建 NSHostingView 造成掉帧
    func warm(music: MusicBridge) {
        self.music = music
        if panel == nil { _ = ensurePanel(music: music) }
    }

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
        visible = true
        returning = false
        expanded = false
        revealed = false
        enterTime = nil; leaveTime = nil
        p.ignoresMouseEvents = true
        let target = restFrame
        let start = CGRect(x: originFrame.midX - collapsedSize.width / 2,
                           y: originFrame.midY - collapsedSize.height / 2,
                           width: collapsedSize.width, height: collapsedSize.height)
        p.setFrame(start, display: false)
        p.alphaValue = 0.9
        p.orderFrontRegardless()
        startMonitoring()
        NSAnimationContext.runAnimationGroup { c in
            c.duration = 0.5
            c.timingFunction = CAMediaTimingFunction(name: .easeOut)
            p.animator().setFrame(target, display: false)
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
        panel = nil
        cardPanel = nil
        music = nil
        onAction = nil
    }

    @discardableResult
    private func ensurePanel(music: MusicBridge) -> NSPanel {
        if let panel { return panel }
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
        let host = NSHostingView(rootView: MiniPillView(music: music, onTap: { [weak self] in self?.expand() }))
        host.frame = CGRect(origin: .zero, size: collapsedSize)
        p.contentView = host
        panel = p
        return p
    }

    private func ensureCardPanel() -> NSPanel {
        if let card = cardPanel { return card }
        let p = NSPanel(contentRect: expandedFrame, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 6)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        p.ignoresMouseEvents = false
        p.becomesKeyOnlyIfNeeded = true
        p.alphaValue = 0
        let host = NSHostingView(rootView: MiniPopupView(
            music: music!,
            onAction: { [weak self] action in self?.handleAction(action) },
            onClose: { [weak self] in self?.collapse() }
        ))
        host.frame = CGRect(origin: .zero, size: expandedSize)
        p.contentView = host
        cardPanel = p
        return p
    }

    private func startMonitoring() {
        stopMonitoring()
        // 用轻量定时器查询鼠标位置, 不再监听全局/本地 mouseMoved 事件(鼠标移动时每秒上百个事件)
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func stopMonitoring() {
        timer?.invalidate(); timer = nil
    }

    private func tick() {
        guard let p = panel, visible, !expanded, !returning else { return }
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
            p.animator().setFrame(on ? revealFrame : restFrame, display: false)
            p.animator().alphaValue = on ? 1 : restAlpha
        }
    }

    private func expand() {
        guard let p = panel, visible, !expanded else { return }
        expanded = true
        revealed = true
        enterTime = nil; leaveTime = nil
        stopMonitoring()
        p.ignoresMouseEvents = true
        let card = ensureCardPanel()
        card.setFrame(expandedFrame, display: true)
        card.alphaValue = 0
        card.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup({ c in
            c.duration = 0.2
            c.timingFunction = CAMediaTimingFunction(name: .easeOut)
            card.animator().alphaValue = 1
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.expanded else { return }
                self.panel?.orderOut(nil)
            }
        })
    }

    private func collapse() {
        guard let card = cardPanel, expanded else { return }
        expanded = false
        leaveTime = nil
        NSAnimationContext.runAnimationGroup({ c in
            c.duration = 0.16
            card.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, !self.expanded else { return }
                card.orderOut(nil)
                guard let p = self.panel, self.visible else { return }
                p.setFrame(self.revealFrame, display: false)
                p.alphaValue = 1
                p.ignoresMouseEvents = false
                p.orderFrontRegardless()
                self.revealed = true
                self.enterTime = nil; self.leaveTime = nil
                self.startMonitoring()
            }
        })
    }

    private func handleAction(_ action: MiniPlaybackAction) {
        NSLog("AS mini action \(action)")
        onAction?(action)
        slideBackAndHide()
    }

    /// 点击播放/上一首/下一首后: 收起卡片, 小条滑回原控制条位置并淡出, 同时交给 Display 恢复完整画面
    private func slideBackAndHide() {
        guard let p = panel, visible else { return }
        returning = true
        expanded = false
        revealed = true
        enterTime = nil; leaveTime = nil
        p.ignoresMouseEvents = true
        stopMonitoring()
        cardPanel?.alphaValue = 0
        cardPanel?.orderOut(nil)
        p.setFrame(revealFrame, display: false)
        p.alphaValue = 1
        p.orderFrontRegardless()
        let target = CGRect(x: originFrame.midX - collapsedSize.width / 2,
                            y: originFrame.midY - collapsedSize.height / 2,
                            width: collapsedSize.width, height: collapsedSize.height)
        NSAnimationContext.runAnimationGroup({ c in
            c.duration = 0.42
            c.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            p.animator().setFrame(target, display: false)
            p.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor in self?.finishHide() }
        })
    }

    private func finishHide() {
        stopMonitoring()
        panel?.orderOut(nil)
        cardPanel?.orderOut(nil)
        cardPanel?.alphaValue = 0
        visible = false
        expanded = false
        revealed = false
        returning = false
        enterTime = nil; leaveTime = nil
    }
}

/// 细进度条: 数值每 0.25 秒更新一次, 宽度用线性动画在显卡上连续过渡, 任何刷新率下都平滑
struct MiniProgressBar: View {
    let frac: Double
    var height: CGFloat = 3
    var fillOpacity: Double = 0.85
    var minWidth: CGFloat = 2
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.2))
                Capsule().fill(.white.opacity(fillOpacity))
                    .frame(width: max(minWidth, g.size.width * CGFloat(min(1, max(0, frac)))))
                    .animation(.linear(duration: 0.25), value: frac)
            }
        }
        .frame(height: height)
    }
}

private struct MiniPillView: View {
    @ObservedObject var music: MusicBridge
    var onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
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
                    TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                        let dur = max(music.track?.duration ?? 1, 1)
                        let pos = min(dur, max(0, music.position))
                        MiniProgressBar(frac: dur > 0 ? pos / dur : 0)
                    }
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .frame(width: 210, height: 46)
            .background(RoundedRectangle(cornerRadius: 14).fill(.black.opacity(0.62)))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(.white.opacity(0.16), lineWidth: 1))
            .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
        }
        .buttonStyle(.plain)
        .help("点击展开播放器")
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
            TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                let dur = max(music.track?.duration ?? 1, 1)
                let pos = min(dur, max(0, music.position))
                let frac = dur > 0 ? pos / dur : 0
                VStack(spacing: 4) {
                    MiniProgressBar(frac: frac, height: 5, fillOpacity: 0.9, minWidth: 3)
                    HStack {
                        Text(fmt(pos)); Spacer(); Text("-" + fmt(dur - pos))
                    }
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.55))
                }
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
