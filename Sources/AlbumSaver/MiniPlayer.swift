import SwiftUI
import AppKit
import QuartzCore

enum MiniPlaybackAction {
    case previous, playPause, next
}

/// 暂停/关闭 Music 后留在桌面左上角的迷你条:
/// 平时半透明贴在角落, 鼠标悬停变清晰; 点击后不再展开小窗, 而是直接进入全屏,
/// 全屏画面显示暂停中的歌曲与控制, 用户可以选择继续播放、切歌, 或关闭/按 Esc 回到专辑封面墙。
///
/// 性能要点: 迷你条(210x46)是固定尺寸窗口, 悬停/滑出动画只改窗口位置与透明度,
/// 不在动画过程中逐帧改窗口尺寸; 悬停检测用轻量定时器查询鼠标位置, 不用鼠标事件洪流。
@MainActor
final class MiniPlayerController {
    private var panel: NSPanel?
    private weak var music: MusicBridge?
    private weak var screen: NSScreen?
    private var timer: Timer?
    private var enterTime: Date?
    private var leaveTime: Date?
    private var visible = false
    private var revealed = false
    private var onOpen: (() -> Void)?

    private let collapsedSize = CGSize(width: 210, height: 46)
    private let restAlpha: CGFloat = 0.46

    private var topY: CGFloat { (screen?.frame.maxY ?? 900) - 92 }
    private var leftX: CGFloat { (screen?.frame.minX ?? 0) + 14 }
    private var restFrame: CGRect {
        CGRect(x: leftX, y: topY - collapsedSize.height, width: collapsedSize.width, height: collapsedSize.height)
    }
    private var revealFrame: CGRect { restFrame.offsetBy(dx: 8, dy: 0) }
    /// 原桌面控制条位置(用于暂停时从控制条位置滑到左上角)
    private var originFrame: CGRect = .zero

    /// 预创建迷你条面板(不显示), 避免暂停那一刻才创建 NSHostingView 造成掉帧
    func warm(music: MusicBridge) {
        self.music = music
        if panel == nil { _ = ensurePanel(music: music) }
    }

    func show(music: MusicBridge, from: CGRect?, screen: NSScreen? = nil, onOpen: @escaping () -> Void) {
        self.music = music
        self.onOpen = onOpen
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

    /// 完整画面恢复或进入全屏时调用: 立即收起
    func hide() {
        guard visible else { return }
        NSLog("AS mini hide")
        finishHide()
    }

    /// 退出 App 时调用
    func detach() {
        finishHide()
        panel = nil
        music = nil
        onOpen = nil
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
        let host = NSHostingView(rootView: MiniPillView(music: music, onTap: { [weak self] in self?.open() }))
        host.frame = CGRect(origin: .zero, size: collapsedSize)
        p.contentView = host
        panel = p
        return p
    }

    private func startMonitoring() {
        stopMonitoring()
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func stopMonitoring() {
        timer?.invalidate(); timer = nil
    }

    private func tick() {
        guard let p = panel, visible else { return }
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

    /// 点击悬浮条: 交给 Display 直接进入全屏(暂停中的歌曲画面), 不显示小窗
    private func open() {
        guard visible else { return }
        NSLog("AS mini open overlay")
        onOpen?()
    }

    private func finishHide() {
        stopMonitoring()
        panel?.orderOut(nil)
        visible = false
        revealed = false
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
        .help("点击打开全屏播放画面")
    }
}
