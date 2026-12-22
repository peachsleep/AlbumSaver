<div align="center">
  <img src="website/assets/app-icon.png" width="120" alt="AlbumSaver 图标">
  <h1>为 macOS 设计的动态壁纸与专辑墙，支持 Apple Music / QQ音乐 / 网易云音乐</h1>
  <p>把正在播放的歌，铺满整个桌面。</p>
  <p>
    <a href="website/downloads/AlbumSaver-1.0.0.dmg">下载 DMG</a>
    ·
    <a href="website/downloads/安装说明.txt">安装说明</a>
  </p>
</div>

AlbumSaver 是一个常驻 macOS 菜单栏的免费小工具。它读取 Apple Music、QQ音乐、网易云音乐正在播放的歌曲，把专辑封面铺成一面缓慢流动的封面墙，并在播放时显示大封面、歌词、进度条和播放控制。

## 截图

### 动态演示

![AlbumSaver 歌词屏保动态演示](docs/screenshots/demo-lyrics.gif)

### 桌面壁纸：歌词屏保

![AlbumSaver 桌面壁纸歌词屏保](docs/screenshots/desktop-wallpaper.jpg)

播放音乐时，歌词屏保作为动态壁纸铺在桌面上：左侧封面与歌名、右侧逐行高亮歌词，配合深色渐变背景与半透明菜单栏。

### 全屏盖住：正在播放

![AlbumSaver 全屏播放画面](docs/screenshots/fullscreen-nowplaying.jpg)

播放时切到全屏，画面只剩这首歌：大封面、跟随高亮的歌词、进度条、播放键和音量条。按 `Esc` 即可退出全屏。

### 桌面层（非全屏）：专辑封面墙

![AlbumSaver 桌面封面墙](docs/screenshots/desktop-wall.jpg)

不打开播放画面时，专辑封面墙会铺在桌面上缓慢流动；同时应用会把系统壁纸换成同色系的深色渐变，让半透明菜单栏保持深色、白色图标清晰可读。

## 主要功能

- **专辑封面墙**：可从 Apple Music 最近播放与资料库、QQ音乐歌单与最近播放、网易云音乐歌单与最近播放、公开榜单以及自己导入的图片获取封面；每张封面只读一次，原图不裁剪。
- **两种显示方式**：
  - **桌面层**：封面墙作为动态壁纸铺在桌面图标后面；播放时显示歌曲画面，暂停后可以收成左上角的迷你条。
  - **全屏盖住**：播放时用无边框窗口盖住整个屏幕，只留下当前歌曲和歌词。
- **歌词跟随**：自动联网匹配逐行歌词，支持原文与翻译，随播放进度滚动高亮；歌词会缓存到本地，交换过慢或找不到时先按无歌词排版居中显示封面。
- **播放控制**：封面墙和全屏画面都可以播放/暂停、上一首、下一首、拖动进度、调节音量和系统音量。
- **三个音乐平台**：Apple Music、QQ音乐、网易云音乐可同时运行；可在设置里调整平台优先级，同时只在播放时自动切换当前显示的歌曲。
- **其他**：空闲自动进入全屏、封面墙与歌曲画面亮度调节、多选图片导入并即时刷新、首次启动欢迎引导与进入软件后的分步设置引导、自定义封面墙刷新。

## 系统要求

- **macOS 15.0 及以上**（Apple Silicon 与 Intel 通用二进制）。
- 读取 **QQ音乐 / 网易云音乐** 的正在播放信息需要 **macOS 15.4 或更新版本**（原因见下文“实现原理”）。
- **需要保持对应的音乐软件在运行**，并先在音乐软件里播放一首歌。
- 首次启动时系统会请求以下权限：
  - **自动化（Apple Music）**：读取歌曲名、歌手、专辑、专辑封面、播放进度，并发送播放控制；这是 Apple Music 正常工作的必需权限。
  - **辅助功能（可选，QQ音乐控制需要）**：用来点按 QQ音乐菜单栏里的「播放控制」菜单项，把播放/暂停、上一首、下一首发送给 QQ音乐，避免误控制其他播放器。
- 应用**没有开发者签名和公证**，第一次打开时需要在「系统设置 → 隐私与安全性」里点一次「仍要打开」（或右键选择“打开”）。具体步骤见《安装说明》。

## 安装与卸载

1. 打开 `AlbumSaver-1.0.0.dmg`，把 `AlbumSaver` 拖进「应用程序」文件夹。
2. 首次打开时按系统提示放行。若之前装过旧版本，覆盖安装后如果辅助功能控制失效，去「系统设置 → 隐私与安全性 → 辅助功能」里把 AlbumSaver 关掉再打开一次即可。
3. 从菜单栏的 AlbumSaver 图标可以打开主窗口、设置、立即全屏、导入图片、刷新封面墙和使用引导。
4. 卸载：从菜单栏选择「退出」，然后把「应用程序」里的 `AlbumSaver.app` 拖进废纸篓。正常退出时应用会自动还原原来的桌面壁纸。

> 如果应用异常退出导致壁纸没有还原：重新打开 AlbumSaver，在设置里关闭「桌面层时替换壁纸，让菜单栏变深色」或退出应用，即可从备份恢复原壁纸。

## 关于联网（建议连接 Wi-Fi）

**连接网络体验更佳**，主要在以下几处会访问网络：

- **歌词**：默认向 [LRCLIB](https://lrclib.net) 查询歌词；如果在设置里打开「允许使用非官方歌词源（网易云）」，还会用歌名和歌手名向 `music.163.com` 查询。歌词下载后会缓存，同一首歌之后离线也能显示。首句歌词出现前可能需要等待网络返回，或者因为匹配不到暂时没有歌词。
- **专辑封面**：封面墙会从 Apple Music、QQ音乐、网易云音乐和公开榜单获取专辑封面并缓存到本地。第一次启动或刷新封面墙时可能需要 1–3 分钟下载封面；网络差时会更慢或只显示已缓存的封面。
- **网易云高清封面**：正在播放的网易云音乐会优先通过公开接口取更大的专辑图，失败时退回系统提供的低清图。

**不联网也能使用**：已经缓存过的封面和歌词仍会显示，播放/暂停、切歌、进度和音量等本地控制也可以正常使用；只是新歌曲可能没有歌词或封面。应用不需要登录账号，也不会上传你的播放记录。

## 构建方法

需要 macOS 15+、Xcode 或至少 Command Line Tools（提供 `swift`、`clang`、`lipo`、`iconutil` 等）。项目使用 Swift Package Manager 管理，仓库根目录包含构建脚本：

```bash
# 1) 构建通用二进制 App（arm64 + x86_64），生成 build/AlbumSaver.app
./build_app.sh

# 2) 打 DMG（拖拽安装镜像；需要 Python 包 dmgbuild：pip3 install dmgbuild）
./build_dmg.sh

# 3) 可选：打 pkg 安装包（需要自定义安装界面资源）
./build_pkg.sh
```

- `Package.swift` 里有两个 target：
  - **`MediaRemoteBridge`**（Objective-C）：通过 `dlopen` / `dlsym` 动态加载系统私有框架 `MediaRemote.framework`，查询和向指定播放器发送媒体命令。
  - **`AlbumSaver`**（SwiftUI + AppKit，Swift 5 语言模式）：应用本体，链接系统 `sqlite3` 读取音乐软件本地数据库中的歌单/最近播放。
- `build_app.sh` 分别以 `arm64-apple-macosx15.0` 和 `x86_64-apple-macosx15.0` 编译后用 `lipo` 合成通用二进制；同时单独把 `Sources/MediaRemoteHelper/mrhelper.m` 编译成通用 `libMRRead.bundle`，连同 `mrhelper.pl`、应用图标和中文本地化资源放进 App 包，最后做 ad-hoc 签名。
- 打包所需的图标、安装背景等素材由 `packaging/make_cat_assets.py` 用 Pillow 生成。
- 有开发者账号时，`build_pkg.sh` 支持通过 `APP_SIGN_IDENTITY`、`INSTALLER_IDENTITY`、`NOTARY_PROFILE` 环境变量做 Developer ID 签名和公证；不设置这些环境变量时就是面向 GitHub 分发的未公证版本。

## 实现原理

### 1. 正在播放信息、封面和歌词从哪里来

**Apple Music** 使用系统自带的 AppleScript 接口：

- 轮询 `player state`、`current track` 的歌名、歌手、专辑、时长、`player position`；
- 通过 `raw data of artwork 1 of current track` 读取专辑封面；
- 播放控制、进度跳转、音量调整通过 `tell application "Music" to ...` 发送。

**QQ音乐 / 网易云音乐** 没有完整的 AppleScript 接口，应用通过 macOS 的 **MediaRemote** 私有框架读取正在播放信息：

- `Sources/MediaRemoteBridge` 和 `Sources/MediaRemoteHelper` 会 `dlopen` 系统私有框架 `MediaRemote.framework`，用 `MRNowPlayingRequest` / `MRMediaRemoteSendCommandToApp` 等接口按 bundle id 查询指定播放器的曲目、进度、播放状态、封面和发送媒体命令。
- macOS 15.4 起，普通第三方进程直接读取 MediaRemote 会收到 `Operation not permitted`。因此应用内置了一个 `libMRRead.bundle`，由系统自带的 `/usr/bin/perl`（运行身份带 `com.apple.*`）通过 `DynaLoader` 加载，再用 stdin/stdout 的 JSON 协议与应用通信，继续读取曲目信息和封面。
- 网易云音乐会先尝试通过 `music.163.com/api/song/detail` 换取更高清的专辑封面，失败再退回 MediaRemote 的低清图。
- **播放控制**：
  - 网易云音乐通过 URL scheme `orpheus://<base64(JSON)>` 发送播放、暂停、上一首、下一首、跳转等命令，不抢前台焦点；
  - QQ音乐通过**辅助功能（Accessibility）**点按它菜单栏里的「播放控制」菜单项。没有辅助功能权限时，只有系统当前“正在播放”应用确实是 QQ音乐才走 MediaRemote，否则回滚界面状态并提示授权，避免点击按钮却控制了 Bilibili 或其他播放器。

**歌词** 由 `LyricsService` 异步获取并写入 `~/Library/Caches/AlbumSaver/lyrics` 缓存：

- 默认使用公开的 **LRCLIB** 接口，根据歌名、歌手、专辑和时长逐级匹配；
- 在设置里打开「允许使用非官方歌词源（网易云）」后，会改用 `music.163.com` 的搜索与歌词接口（中文歌优先）并辅以 LRCLIB 兜底；该开关默认关闭；
- 解析 LRC 时间轴，同时保留原文和翻译行，按播放进度计算当前高亮行。

**专辑封面墙** 的封面来自本地与网络多种来源，由 `CoverLibrary` / `WallSources` 统一调度：

- 用户导入的图片（`~/Library/Application Support/AlbumSaver/uploads`）；
- Apple Music 最近播放/资料库、QQ音乐本地 `qqmusic.sqlite` 中的歌单与最近播放（只读打开，不修改）、网易云本地 `sqlite_storage.sqlite3` 中的最近播放与歌单；
- 本地缺少的网易云曲目通过 `music.163.com` 公开接口补齐封面，QQ音乐封面按专辑 mid 拼接 `y.qq.com` 图片地址；
- 数量不足时用 Apple / QQ音乐 / 网易云的公开榜单补足；
- 封面下载后缓存到 `~/Library/Caches/AlbumSaver/covers`，界面用 Core Animation 图层做整行反向缓慢滚动，不依赖 CPU 逐帧绘制。

### 2. 壁纸与菜单栏变深色是如何实现的

macOS 的菜单栏是半透明材质，颜色由它背后的**桌面壁纸**决定；没有公开 API 能直接指定菜单栏背景色。AlbumSaver 采用的做法是“**换一张深色壁纸**”：

1. 用 SwiftUI 的 `MeshGradient` 渲染一张 480×300 的深色渐变图（底色接近黑色，顶部更暗），保存到 `~/Library/Caches/AlbumSaver/menubar/`；
2. 首次替换前，把系统壁纸配置 `~/Library/Application Support/com.apple.wallpaper/Store/Index.plist` 整份备份到 `~/Library/Application Support/AlbumSaver/wallpaper-backup/Index.plist`；
3. 调用 `NSWorkspace.setDesktopImageURL` 把当前桌面的壁纸换成深色图；
4. 因为系统会忽略“重新设置为同一个文件”的请求，每次重新染色都会生成一张新文件名的深色图再调用设置接口；切换 Space、唤醒或解锁后也会重新设置几次，避免菜单栏又变回原壁纸的黄色；
5. 替换前还会记录每个显示器原壁纸的图片文件（`wallpaper-backup/original-images.plist`）。锁屏时用公开接口把桌面换回原壁纸图片，让锁屏界面显示用户自己的壁纸；解锁后再用公开接口换回新的深色图——这是一次真实的“原壁纸→深色壁纸”变化，系统会据此重新计算菜单栏的材质和文字颜色。之后按 0.9 / 2.2 / 5 / 9 / 15 / 25 / 40 / 60 秒重试，并每 2 秒检查一次当前桌面实际壁纸，被系统改回原壁纸就自动补回；锁屏期间不会触发自动全屏；
6. 早期版本在锁屏时直接写回备份的 `Index.plist` 并重启 `WallpaperAgent`，容易和系统自己的写入竞争：配置看起来已经换成深色图，但桌面或菜单栏仍停留在旧壁纸的样式，而且之后反复设置同样的深色图也不会刷新。现在锁屏还原与解锁重新染色都只走 `NSWorkspace.setDesktopImageURL` / `desktopImageURL`，保持系统各环节状态一致；只有拿不到原壁纸文件（动态/纯色壁纸等）时才退回写备份配置的兜底方式。若解锁后一直没发生过真实的浅→深切换，应用会在约 5 秒时补一次“原壁纸→深色”的快速过渡（中间原壁纸只停留约 0.35 秒）强制系统重算菜单栏；
7. 退出应用、关闭「桌面层时替换壁纸」或退出桌面层时，只有当前桌面实际壁纸仍是应用生成的图（或锁屏时由应用换回的那张原图）时才用备份还原原配置，不会覆盖用户后来手动换的壁纸；系统重置产生的极简默认配置，或完全没有图片引用的默认纯色配置，不会覆盖已有备份；
8. 壁纸与菜单栏相关操作会写入 `~/Library/Application Support/AlbumSaver/logs/tint.log`（超过 512KB 自动轮转），方便排查锁屏/解锁后的问题。

> 注意：这个功能会实际修改系统壁纸；兜底还原时会写回备份的系统壁纸配置并重启 `WallpaperAgent`。如果系统升级改变配置结构或锁屏机制，可能需要适配。关闭该开关或正常退出应用即可恢复原壁纸。

### 3. 窗口与显示方式

- **桌面层**：无边框窗口置于 `desktopWindow` 层级之上、桌面图标之下，铺满每块屏幕，不拦截鼠标事件，因此看起来像动态壁纸。
- **全屏盖住**：无边框窗口提升到 `screenSaver` 层级，盖住菜单栏和 Dock；按 `Esc` 退出，控制条独立渲染在上层。
- 两种方式之间切换时尽量复用窗口和封面墙视图，保持滚动位置连续；主窗口、设置页与播放画面共用同一套 SwiftUI 视图和配色提取逻辑。

## 注意事项与已知限制

- QQ音乐、网易云音乐的正在播放读取依赖 MediaRemote 私有接口和系统 `perl` 的权限行为，属于系统未公开能力，**macOS 系统更新后可能失效**；当前在 macOS 15.4+ 上验证可用。
- QQ音乐的播放/暂停/上一首/下一首依赖**辅助功能权限**；授权后如果菜单栏图标被隐藏或系统更新修改菜单结构，可能需要重新打开辅助功能授权，跳转进度则仅在 QQ音乐是系统当前“正在播放”应用时可用。
- 命令行里直接打开 App 或覆盖安装后，自动化/辅助功能权限可能需要重新确认一次。
- 歌词匹配依赖歌名、歌手、专辑；冷门歌曲、翻唱或名称差异较大的曲目可能找不到歌词或匹配错误。
- 封面墙首次加载需要下载大量专辑封面，网络较慢时可能要等 1–3 分钟；应用会先显示已经缓存的封面。
- 本应用是免费个人项目，没有签名和公证；请只从本仓库 Releases 或下方源码自行构建后使用。

## 目录结构

```
Sources/AlbumSaver/                 SwiftUI / AppKit 应用源码
Sources/MediaRemoteBridge/          MediaRemote 动态加载与媒体命令（Objective-C）
Sources/MediaRemoteHelper/          由系统 perl 加载的 libMRRead.bundle 源码
packaging/                          图标、安装器资源与打包脚本
website/                            产品介绍网站（可直接部署到 GitHub Pages / Cloudflare Pages）
docs/screenshots/                   README 截图
build_app.sh / build_dmg.sh / build_pkg.sh
```

## 开源协议

本项目采用 [MIT License](LICENSE)。你可以自由使用、修改、分发，甚至用于商业用途，只需保留版权声明。

---

<details>
<summary>🙇 一点说明</summary>

此项目由 DeepSeek V4.1 Flash & Pro 构建，只有测试工作和提出需求是本人做的。还请多多指教 (๑•̀ㅂ•́)و✧

</details>
