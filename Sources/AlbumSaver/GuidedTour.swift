import SwiftUI
import AppKit
import Combine

/// 进入软件后的"一步步认识设置"引导：右侧打开真实的设置面板并自动滚动/高亮对应板块，
/// 左侧显示引导卡片（上一步 / 下一步 / 跳过）。首次完成欢迎页后自动开始，也可从菜单栏"使用引导…"重新查看。
@MainActor
final class GuidedTourController: ObservableObject {
    static let doneKey = "guidedTourV1Done"

    struct Step {
        let id: String
        let title: String
        let body: String
        /// 设置面板里需要高亮/滚动的板块 id；nil 表示这一步只看主窗口或结束提示
        let section: String?
        let nextTitle: String
    }

    static let steps: [Step] = [
        Step(id: "intro",
             title: "先认识一下主界面",
             body: "播放音乐时，这里会显示专辑封面、歌曲信息和歌词；没有播放时显示专辑封面墙。\n\n右上角的齿轮是设置入口。接下来花半分钟，带你看一遍常用设置。",
             section: nil,
             nextTitle: "下一步"),
        Step(id: "runmode",
             title: "设置 · 运行方式",
             body: "开机自动运行：打开后不用手动开 App，播放音乐就会自动显示。\n\n启动时打开主窗口：关掉后会安静地在后台运行。\n\n这些保持默认就可以，之后随时能改。",
             section: "run",
             nextTitle: "下一步"),
        Step(id: "platform",
             title: "设置 · 音乐平台",
             body: "支持 Apple Music、QQ音乐、网易云音乐。哪个平台开始播放就显示哪个；同时播放时按这里从上到下的顺序选择。\n\n拖动就能调整顺序。",
             section: "platform",
             nextTitle: "下一步"),
        Step(id: "wall",
             title: "设置 · 专辑墙",
             body: "这里可以选择专辑墙优先取哪个平台的封面，也可以拖动排序。你自己导入的图片始终排在最前面。\n\n切换或刷新可能需要等待 1–3 分钟，属于正常现象。",
             section: "wall",
             nextTitle: "下一步"),
        Step(id: "playmode",
             title: "设置 · 播放方式与亮度",
             body: "「播放时」可以选择显示在桌面壁纸、全屏盖住，或关闭自动显示。\n\n下面的「亮度」滑块可以调整专辑墙和播放画面的明暗。",
             section: "playmode",
             nextTitle: "下一步"),
        Step(id: "lyrics",
             title: "设置 · 歌词",
             body: "部分歌词可能无法很快地显示，这是因为歌词需要联网获取，有些歌曲需要多等一会儿，或者暂时找不到对应的歌词。\n\n打开下面这个开关，能够让更多歌曲更快地获得歌词；不打开也不影响使用，只是部分歌曲可能会有歌词不显示的情况。",
             section: "lyrics",
             nextTitle: "下一步"),
        Step(id: "done",
             title: "设置看完啦，可以开始使用",
             body: "现在打开你的音乐软件（Apple Music、QQ音乐或网易云音乐），播放一首歌就可以开始了。\n\n连接网络体验更佳哦～",
             section: nil,
             nextTitle: "开始使用"),
    ]

    @Published private(set) var isActive = false
    @Published private(set) var index = 0

    let router = SettingsRouter()
    private var cardPanel: TourCardPanel?
    private var settingsPanel: NSPanel?
    private static let cardSize = NSSize(width: 404, height: 318)
    private static let settingsSize = NSSize(width: 460, height: 640)

    var currentStep: Step? {
        guard isActive, Self.steps.indices.contains(index) else { return nil }
        return Self.steps[index]
    }

    var totalSteps: Int { Self.steps.count }

    func start() {
        if isActive { return }
        Core.shared.settings.isPresented = false
        Core.shared.showMainWindow()
        ensurePanels()
        isActive = true
        index = 0
        applyCurrentStep(firstShow: true)
    }

    func next() {
        guard isActive else { return }
        if index >= Self.steps.count - 1 {
            finish()
        } else {
            index += 1
            applyCurrentStep(firstShow: false)
        }
    }

    func previous() {
        guard isActive, index > 0 else { return }
        index -= 1
        applyCurrentStep(firstShow: false)
    }

    /// 跳过或完成引导
    func finish() {
        guard isActive else { return }
        UserDefaults.standard.set(true, forKey: Self.doneKey)
        isActive = false
        cardPanel?.orderOut(nil)
        settingsPanel?.orderOut(nil)
        router.highlight = nil
        router.scrollTarget = nil
        router.isPresented = false
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - 步骤应用

    private func applyCurrentStep(firstShow: Bool) {
        let step = Self.steps[index]
        if step.section != nil {
            showSettingsPanel(firstShow: firstShow, section: step.section)
        } else {
            settingsPanel?.orderOut(nil)
            router.highlight = nil
            router.scrollTarget = nil
        }
        positionPanels()
        cardPanel?.orderFrontRegardless()
        cardPanel?.makeKey()
    }

    private func showSettingsPanel(firstShow: Bool, section: String?) {
        ensurePanels()
        guard let panel = settingsPanel else { return }
        positionSettingsPanel()
        panel.orderFrontRegardless()
        router.highlight = section
        router.scrollTarget = nil
        guard let section else { return }
        let delay = firstShow ? 0.22 : 0.08
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.isActive else { return }
            withAnimation(.easeInOut(duration: 0.3)) {
                self.router.scrollTarget = section
            }
        }
    }

    // MARK: - 面板创建与定位

    private func ensurePanels() {
        if cardPanel == nil {
            let p = TourCardPanel(contentRect: NSRect(origin: .zero, size: Self.cardSize),
                                  styleMask: [.borderless, .nonactivatingPanel],
                                  backing: .buffered, defer: false)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.hidesOnDeactivate = false
            p.isReleasedWhenClosed = false
            p.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            let host = NSHostingView(rootView: GuidedTourCardView(tour: self))
            host.frame = NSRect(origin: .zero, size: Self.cardSize)
            host.autoresizingMask = [.width, .height]
            p.contentView = host
            cardPanel = p
        }
        if settingsPanel == nil {
            let p = NSPanel(contentRect: NSRect(origin: .zero, size: Self.settingsSize),
                            styleMask: [.titled], backing: .buffered, defer: false)
            p.title = "设置"
            p.isReleasedWhenClosed = false
            p.level = .floating
            p.hidesOnDeactivate = false
            p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            p.standardWindowButton(.closeButton)?.isHidden = true
            p.standardWindowButton(.miniaturizeButton)?.isHidden = true
            p.standardWindowButton(.zoomButton)?.isHidden = true
            let host = NSHostingView(rootView: SettingsView(display: Core.shared.display,
                                                             wall: Core.shared.wall,
                                                             router: router))
            host.frame = NSRect(origin: .zero, size: Self.settingsSize)
            host.autoresizingMask = [.width, .height]
            p.contentView = host
            settingsPanel = p
        }
    }

    private func positionSettingsPanel() {
        guard let panel = settingsPanel else { return }
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let main = Core.shared.mainWindowFrame ?? visible
        let size = panel.frame.size
        var x = main.maxX - size.width - 18
        var y = main.midY - size.height / 2
        x = min(max(x, visible.minX + 14), visible.maxX - size.width - 14)
        y = min(max(y, visible.minY + 14), visible.maxY - size.height - 14)
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    private func positionPanels() {
        guard let card = cardPanel else { return }
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let main = Core.shared.mainWindowFrame ?? visible
        let cw = Self.cardSize.width, ch = Self.cardSize.height
        let step = Self.steps[index]
        var origin = NSPoint.zero

        if step.section != nil, let settings = settingsPanel, settings.isVisible {
            let sf = settings.frame
            let leftX = sf.minX - cw - 18
            if leftX >= visible.minX + 12 {
                origin = NSPoint(x: leftX, y: sf.midY - ch / 2)
            } else {
                // 屏幕空间不够时放到设置面板下方/左边可见区域
                origin = NSPoint(x: max(visible.minX + 12, sf.minX - cw - 8),
                                 y: max(visible.minY + 12, sf.minY - ch - 10))
            }
        } else if index == 0 {
            // 指向右上角齿轮附近
            origin = NSPoint(x: main.maxX - cw - 34, y: main.maxY - ch - 82)
        } else {
            origin = NSPoint(x: main.midX - cw / 2, y: main.midY - ch / 2)
        }
        origin.x = min(max(origin.x, visible.minX + 12), visible.maxX - cw - 12)
        origin.y = min(max(origin.y, visible.minY + 12), visible.maxY - ch - 12)
        card.setFrameOrigin(origin)
    }
}

/// 引导卡片窗口: 无边框、不激活 App 但可以成为 key 接收按钮点击
final class TourCardPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

struct GuidedTourCardView: View {
    @ObservedObject var tour: GuidedTourController

    private let accent = Color(red: 0.42, green: 0.35, blue: 0.90)
    private let ink = Color(red: 0.19, green: 0.17, blue: 0.29)
    private let subInk = Color(red: 0.38, green: 0.36, blue: 0.50)

    var body: some View {
        if let step = tour.currentStep {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .center) {
                    Text("新手引导 \(tour.index + 1) / \(tour.totalSteps)")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(accent)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(accent.opacity(0.11)))
                    Spacer()
                    Button("跳过引导") { tour.finish() }
                        .buttonStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundStyle(subInk.opacity(0.85))
                }
                Text(step.title)
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(ink)
                    .padding(.top, 12)
                    .fixedSize(horizontal: false, vertical: true)
                Text(step.body)
                    .font(.system(size: 13))
                    .foregroundStyle(subInk)
                    .lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
                Spacer(minLength: 8)
                HStack(spacing: 10) {
                    if tour.index > 0 {
                        Button("上一步") { tour.previous() }
                            .buttonStyle(.bordered)
                            .controlSize(.regular)
                    }
                    Spacer()
                    Button(step.nextTitle) { tour.next() }
                        .buttonStyle(.borderedProminent)
                        .tint(accent)
                        .controlSize(.regular)
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(20)
            .frame(width: 404, height: 318, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color(red: 0.985, green: 0.982, blue: 1.0))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.85), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.28), radius: 24, y: 10)
            .preferredColorScheme(.light)
        }
    }
}
