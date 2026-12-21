import SwiftUI
import AppKit
import ApplicationServices

/// 首次打开的引导弹窗状态; 看完后记在 UserDefaults 里, 之后不再自动弹出(仍可从菜单栏"使用引导…"打开)
@MainActor
final class OnboardingRouter: ObservableObject {
    static let doneKey = "onboardingV1Done"
    @Published var isPresented = false

    var isDone: Bool { UserDefaults.standard.bool(forKey: Self.doneKey) }

    /// 启动时调用: 首次使用则自动打开主窗口并弹出引导
    @discardableResult
    func presentIfFirstLaunch() -> Bool {
        guard !isDone else { return false }
        isPresented = true
        return true
    }

    func complete() {
        UserDefaults.standard.set(true, forKey: Self.doneKey)
        isPresented = false
        // 欢迎页看完后，等弹窗收起再进入"一步步认识设置"的引导
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            Core.shared.tour.start()
        }
    }
}

/// Apple Music 的"自动化"权限(AppleEvent)检测/请求, 不会启动 Music 或播放音乐
enum MusicAutomationPermission {
    enum State { case allowed, notDetermined, denied, unavailable }

    private static let bundleID = "com.apple.Music"

    private static func target() -> AEAddressDesc? {
        var addr = AEAddressDesc()
        let bytes = Array(bundleID.utf8)
        guard AECreateDesc(typeApplicationBundleID, bytes, bytes.count, &addr) == noErr else { return nil }
        return addr
    }

    static func state() -> State {
        guard var addr = target() else { return .unavailable }
        defer { AEDisposeDesc(&addr) }
        let r = AEDeterminePermissionToAutomateTarget(&addr, typeWildCard, typeWildCard, false)
        if r == noErr { return .allowed }
        if r == errAEEventNotPermitted { return .denied }
        if r == errAEEventWouldRequireUserConsent { return .notDetermined }
        // Music 未安装(或系统不支持)时返回其他错误
        return .unavailable
    }

    /// 需要在后台线程调用: 会弹出系统授权提示并等待用户选择
    static func request() -> State {
        guard var addr = target() else { return .unavailable }
        defer { AEDisposeDesc(&addr) }
        let r = AEDeterminePermissionToAutomateTarget(&addr, typeWildCard, typeWildCard, true)
        if r == noErr { return .allowed }
        if r == errAEEventNotPermitted { return .denied }
        if r == errAEEventWouldRequireUserConsent { return .notDetermined }
        return .unavailable
    }

    static func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(url)
        }
    }
}

struct OnboardingView: View {
    @ObservedObject var router: OnboardingRouter
    @State private var musicState: MusicAutomationPermission.State = MusicAutomationPermission.state()
    @State private var requestingMusic = false
    @State private var accessibilityTrusted = QQMusicMenuControl.isTrusted

    var body: some View {
        ZStack {
            background
            VStack(spacing: 0) {
                header
                    .padding(.top, 26)
                features
                    .padding(.top, 18)
                permissions
                    .padding(.top, 16)
                Spacer(minLength: 10)
                footer
                    .padding(.bottom, 20)
            }
            .padding(.horizontal, 34)
        }
        .frame(width: 620, height: 585)
        .preferredColorScheme(.light)
        .onAppear { refreshPermissions() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshPermissions()
        }
        .interactiveDismissDisabled()
    }

    private var background: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.98, green: 0.975, blue: 1.0),
                                    Color(red: 0.925, green: 0.945, blue: 1.0)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            // 角落里的音符点缀
            Group {
                note("♫", size: 92, angle: -8, opacity: 0.16, x: 528, y: 58)
                note("♪", size: 54, angle: 10, opacity: 0.22, x: 576, y: 152)
                note("♬", size: 46, angle: -6, opacity: 0.26, x: 44, y: 520)
                note("♪", size: 34, angle: 12, opacity: 0.20, x: 86, y: 66)
            }
        }
        .ignoresSafeArea()
    }

    private func note(_ ch: String, size: CGFloat, angle: Double, opacity: Double, x: CGFloat, y: CGFloat) -> some View {
        Text(ch)
            .font(.system(size: size, weight: .medium, design: .rounded))
            .foregroundStyle(Color(red: 0.42, green: 0.36, blue: 0.86).opacity(opacity))
            .rotationEffect(.degrees(angle))
            .position(x: x, y: y)
            .allowsHitTesting(false)
    }

    private var header: some View {
        VStack(spacing: 10) {
            if let icon = NSApp.applicationIconImage {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 74, height: 74)
                    .shadow(color: Color.black.opacity(0.14), radius: 10, y: 5)
            }
            Text("欢迎使用 AlbumSaver")
                .font(.system(size: 24, weight: .bold))
                .foregroundStyle(Color(red: 0.22, green: 0.19, blue: 0.58))
            Text("把正在播放的音乐，变成你的桌面与屏保")
                .font(.system(size: 13))
                .foregroundStyle(Color(red: 0.42, green: 0.40, blue: 0.54))
        }
    }

    private var features: some View {
        VStack(alignment: .leading, spacing: 10) {
            featureRow(symbol: "square.grid.3x3.fill", tint: Color(red: 0.44, green: 0.38, blue: 0.93),
                       title: "专辑封面墙", detail: "桌面壁纸与全屏展示时，自动轮播 Apple Music、QQ音乐、网易云音乐的封面，也支持导入自己的图片")
            featureRow(symbol: "music.note", tint: Color(red: 0.95, green: 0.55, blue: 0.42),
                       title: "播放画面与歌词", detail: "播放时显示封面、歌曲信息、进度与滚动歌词；暂停后点击左上角迷你条可回到暂停画面")
            featureRow(symbol: "menubar.rectangle", tint: Color(red: 0.35, green: 0.62, blue: 0.95),
                       title: "菜单栏与全屏屏保", detail: "菜单栏图标可快速导入图片、刷新封面墙；空闲时还能自动进入全屏音乐屏保")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.62)))
    }

    private func featureRow(symbol: String, tint: Color, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(Circle().fill(tint))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Color(red: 0.20, green: 0.18, blue: 0.30))
                Text(detail).font(.system(size: 11.5)).foregroundStyle(Color(red: 0.42, green: 0.40, blue: 0.52))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("需要开启的权限")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color(red: 0.36, green: 0.33, blue: 0.50))
            permissionRow(
                symbol: "music.note.list",
                title: "Apple Music 自动化",
                detail: "读取并控制 Apple Music 的播放状态、封面与切歌（仅用 Apple Music 时必须；不播放音乐时不会打扰）",
                trailing: AnyView(musicAccessory)
            )
            Divider().opacity(0.5)
            permissionRow(
                symbol: "hand.tap.fill",
                title: "辅助功能（用于 QQ音乐）",
                detail: "当 Bilibili、浏览器等占用了系统媒体控制时，仍能准确暂停/播放/切歌 QQ音乐（网易云不需要额外权限）",
                trailing: AnyView(accessibilityAccessory)
            )
            Text("现在都可以先跳过，以后在 设置 里随时开启。")
                .font(.system(size: 11))
                .foregroundStyle(Color(red: 0.50, green: 0.48, blue: 0.60))
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.78)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color(red: 0.80, green: 0.78, blue: 0.96).opacity(0.55), lineWidth: 1))
    }

    private func permissionRow(symbol: String, title: String, detail: String, trailing: AnyView) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Color(red: 0.36, green: 0.31, blue: 0.80))
                .frame(width: 30, height: 30)
                .background(Circle().fill(Color(red: 0.90, green: 0.88, blue: 1.0)))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Color(red: 0.20, green: 0.18, blue: 0.30))
                Text(detail).font(.system(size: 11.5)).foregroundStyle(Color(red: 0.42, green: 0.40, blue: 0.52))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            trailing
        }
    }

    @ViewBuilder
    private var musicAccessory: some View {
        switch musicState {
        case .allowed:
            statusPill(text: "已开启", symbol: "checkmark.circle.fill", color: Color(red: 0.18, green: 0.63, blue: 0.38))
        case .unavailable:
            Text("未检测到").font(.system(size: 11.5)).foregroundStyle(.secondary)
        case .notDetermined:
            Button(requestingMusic ? "请求中…" : "授权") {
                requestingMusic = true
                DispatchQueue.global(qos: .userInitiated).async {
                    let result = MusicAutomationPermission.request()
                    DispatchQueue.main.async {
                        requestingMusic = false
                        withAnimation(.easeInOut(duration: 0.2)) { musicState = result }
                    }
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(Color(red: 0.42, green: 0.35, blue: 0.90))
            .controlSize(.small)
            .disabled(requestingMusic)
        case .denied:
            Button("打开设置") { MusicAutomationPermission.openSettings() }
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
    }

    @ViewBuilder
    private var accessibilityAccessory: some View {
        if accessibilityTrusted {
            statusPill(text: "已开启", symbol: "checkmark.circle.fill", color: Color(red: 0.18, green: 0.63, blue: 0.38))
        } else {
            Button("去开启") {
                _ = QQMusicMenuControl.requestTrustPrompt()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    QQMusicMenuControl.openAccessibilitySettings()
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    private func statusPill(text: String, symbol: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
            Text(text)
        }
        .font(.system(size: 11.5, weight: .semibold))
        .foregroundStyle(color)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Capsule().fill(color.opacity(0.12)))
    }

    private var footer: some View {
        HStack {
            Text("使用中遇到问题，可以点菜单栏的 AlbumSaver 图标 →「使用引导…」再次查看")
                .font(.system(size: 11))
                .foregroundStyle(Color(red: 0.48, green: 0.46, blue: 0.58))
            Spacer()
            Button("开始使用") { router.complete() }
                .buttonStyle(.borderedProminent)
                .tint(Color(red: 0.42, green: 0.35, blue: 0.90))
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
        }
    }

    private func refreshPermissions() {
        musicState = MusicAutomationPermission.state()
        accessibilityTrusted = QQMusicMenuControl.isTrusted
    }
}
