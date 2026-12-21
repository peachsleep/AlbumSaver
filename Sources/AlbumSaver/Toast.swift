import AppKit
import SwiftUI

/// 导入/操作反馈的浮动提示: 显示在所有窗口上方(包括全屏画面), 不抢焦点、不拦截鼠标, 3 秒后自动消失
@MainActor
final class ToastCenter: ObservableObject {
    static let shared = ToastCenter()

    enum Kind: Equatable {
        case success, warning, failure

        var symbol: String {
            switch self {
            case .success: return "checkmark.circle.fill"
            case .warning: return "exclamationmark.triangle.fill"
            case .failure: return "xmark.octagon.fill"
            }
        }

        var color: Color {
            switch self {
            case .success: return Color(red: 0.32, green: 0.83, blue: 0.55)
            case .warning: return Color(red: 1.0, green: 0.74, blue: 0.32)
            case .failure: return Color(red: 1.0, green: 0.42, blue: 0.40)
            }
        }
    }

    struct Toast: Identifiable, Equatable {
        let id = UUID()
        let kind: Kind
        let title: String
        let detail: String?
    }

    @Published var toast: Toast?
    private var panel: NSPanel?
    private var dismissTask: Task<Void, Never>?

    private init() {}

    func show(kind: Kind, title: String, detail: String? = nil, duration: TimeInterval = 3.0) {
        dismissTask?.cancel()
        ensurePanel()
        withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
            toast = Toast(kind: kind, title: title, detail: detail)
        }
        panel?.orderFrontRegardless()
        let current = toast?.id
        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard !Task.isCancelled, let self, self.toast?.id == current else { return }
            withAnimation(.easeOut(duration: 0.22)) { self.toast = nil }
        }
    }

    func dismiss() {
        dismissTask?.cancel()
        withAnimation(.easeOut(duration: 0.18)) { toast = nil }
    }

    private func ensurePanel() {
        if let panel { position(panel); return }
        let size = NSSize(width: 580, height: 104)
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let host = NSHostingView(rootView: ToastView(center: self))
        host.frame = NSRect(origin: .zero, size: size)
        host.autoresizingMask = [.width, .height]
        p.contentView = host
        panel = p
        position(p)
    }

    private func position(_ p: NSPanel) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let size = p.frame.size
        let visible = screen.visibleFrame
        let x = visible.midX - size.width / 2
        let y = visible.maxY - size.height - 26
        p.setFrameOrigin(NSPoint(x: x, y: y))
    }
}

struct ToastView: View {
    @ObservedObject var center: ToastCenter

    var body: some View {
        ZStack {
            if let t = center.toast {
                HStack(alignment: .center, spacing: 11) {
                    Image(systemName: t.kind.symbol)
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(t.kind.color)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(t.title)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                        if let detail = t.detail, !detail.isEmpty {
                            Text(detail)
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.78))
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                .frame(width: 540, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color(nsColor: NSColor(calibratedWhite: 0.10, alpha: 0.95)))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(0.32), radius: 18, y: 8)
                .transition(.asymmetric(
                    insertion: .scale(scale: 0.94, anchor: .top).combined(with: .opacity),
                    removal: .opacity
                ))
            }
        }
        .frame(width: 580, height: 104, alignment: .center)
        .allowsHitTesting(false)
    }
}
