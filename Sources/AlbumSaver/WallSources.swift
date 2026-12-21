import Foundation
import AppKit
import SwiftUI

/// 专辑墙的封面来源（内部使用）。设置页只让用户调整三个音乐平台的顺序；
/// “我导入的图片”始终最优先、“榜单补足”始终最后兜底，属于内部逻辑不提供设置。
enum WallSource: String, CaseIterable, Identifiable, Codable, Sendable {
    case uploads
    case appleRecent
    case appleLibrary
    case qqMusic
    case neteaseMusic
    case charts

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .uploads: return "我导入的图片"
        case .appleRecent: return "Apple Music 最近播放"
        case .appleLibrary: return "Apple Music 资料库"
        case .qqMusic: return "QQ音乐 歌单与最近播放"
        case .neteaseMusic: return "网易云音乐 歌单与最近播放"
        case .charts: return "榜单补足（Apple / QQ / 网易云）"
        }
    }

    var platform: MusicPlatform? {
        switch self {
        case .appleRecent, .appleLibrary: return .appleMusic
        case .qqMusic: return .qqMusic
        case .neteaseMusic: return .netease
        default: return nil
        }
    }
}

/// 专辑墙来源顺序设置，保存在 UserDefaults。
/// 对外只有三个音乐平台可排序；导入图片和榜单补足由内部固定处理。
final class WallSettings: ObservableObject {
    static let shared = WallSettings()
    static let defaultsKey = "wallPlatformOrderV2"
    /// 旧版保存的是六个内部来源的顺序，首次升级时按其中的平台先后迁移
    private static let legacyKey = "wallSourceOrderV1"
    /// 设置页里可排序的三个音乐平台
    static let wallPlatforms: [MusicPlatform] = [.appleMusic, .qqMusic, .netease]
    static let defaultPlatformOrder: [MusicPlatform] = [.appleMusic, .qqMusic, .netease]

    @Published var platformOrder: [MusicPlatform] {
        didSet { save() }
    }

    private init() {
        let saved = UserDefaults.standard.stringArray(forKey: Self.defaultsKey) ?? []
        var list = saved.compactMap { MusicPlatform(rawValue: $0) }.filter { Self.wallPlatforms.contains($0) }
        if list.isEmpty {
            // 从旧版六来源顺序里提取平台优先级
            let legacy = UserDefaults.standard.stringArray(forKey: Self.legacyKey) ?? []
            for raw in legacy {
                guard let src = WallSource(rawValue: raw), let p = src.platform,
                      Self.wallPlatforms.contains(p), !list.contains(p) else { continue }
                list.append(p)
            }
        }
        for p in Self.wallPlatforms where !list.contains(p) { list.append(p) }
        platformOrder = list.isEmpty ? Self.defaultPlatformOrder : list
    }

    private func save() {
        UserDefaults.standard.set(platformOrder.map(\.rawValue), forKey: Self.defaultsKey)
    }

    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        var next = platformOrder
        next.move(fromOffsets: source, toOffset: destination)
        guard next != platformOrder else { return }
        platformOrder = next
    }

    func shift(_ platform: MusicPlatform, by delta: Int) {
        guard let i = platformOrder.firstIndex(of: platform) else { return }
        let j = i + delta
        guard platformOrder.indices.contains(j) else { return }
        var next = platformOrder
        next.swapAt(i, j)
        platformOrder = next
    }

    /// 把“三个平台的排序”翻译成内部完整的来源顺序：
    /// 导入图片固定最前 → 三个平台的来源按设置顺序 → 榜单补足固定最后
    static func baseOrder(for platformOrder: [MusicPlatform]) -> [WallSource] {
        var order: [WallSource] = [.uploads]
        for p in platformOrder {
            switch p {
            case .appleMusic: order += [.appleRecent, .appleLibrary]
            case .qqMusic: order.append(.qqMusic)
            case .netease: order.append(.neteaseMusic)
            case .spotify: break
            }
        }
        order.append(.charts)
        // 防止遗漏任何内部来源
        for s in WallSource.allCases where !order.contains(s) { order.append(s) }
        return order
    }

    var baseOrder: [WallSource] { Self.baseOrder(for: platformOrder) }

    /// 当前正在运行的音乐平台 App
    static func runningPlatforms() -> Set<MusicPlatform> {
        var out = Set<MusicPlatform>()
        let apps = NSWorkspace.shared.runningApplications
        for p in MusicPlatform.allCases where apps.contains(where: { $0.bundleIdentifier == p.bundleID }) {
            out.insert(p)
        }
        return out
    }

    /// 哪些来源因"当前只有一个平台在线且它正是活跃平台"而被提升(可给予更多封面配额)
    static func boostedSources(activePlatform: MusicPlatform?, running: Set<MusicPlatform>) -> Set<WallSource> {
        // 只有"仅一个平台在线, 且它正是当前活跃平台"时才提升; 若活跃平台已经退出(activePlatform 还停留在旧值),
        // 不能把已退出的平台提到前面, 应按默认排序展示剩下的在线平台/默认来源
        guard running.count <= 1, let active = activePlatform, running.contains(active) else { return [] }
        switch active {
        case .appleMusic: return [.appleRecent, .appleLibrary]
        case .qqMusic: return [.qqMusic]
        case .netease: return [.neteaseMusic]
        case .spotify: return []
        }
    }

    /// 有效排序：
    /// - 多个音乐平台同时在线：严格按设置里的平台顺序（默认排序为准）
    /// - 只有一个音乐平台在线且它是当前活跃平台：把该平台的封面来源提到最前，让专辑墙随播放平台调整
    static func effectiveOrder(base: [WallSource], activePlatform: MusicPlatform?, running: Set<MusicPlatform>) -> [WallSource] {
        let boost = boostedSources(activePlatform: activePlatform, running: running)
        guard !boost.isEmpty else { return base }
        let boosted = base.filter { boost.contains($0) }
        return boosted + base.filter { !boost.contains($0) }
    }

    static func effectiveOrder(platformOrder: [MusicPlatform], activePlatform: MusicPlatform?, running: Set<MusicPlatform>) -> [WallSource] {
        effectiveOrder(base: baseOrder(for: platformOrder), activePlatform: activePlatform, running: running)
    }
}
