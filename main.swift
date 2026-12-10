import Cocoa
import AVFoundation
import CoreImage

// MARK: - 桌面层窗口（不吃焦点、不响应鼠标）

final class WallpaperWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    // 关掉 AppKit 的边框约束，允许窗口铺满整块屏幕（外扩后不留缝）
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        return frameRect
    }
}

final class WallpaperView: NSView {
    /// 前景：画面。默认铺满裁切；只有竖屏视频才按"完整显示"
    let playerLayer = AVPlayerLayer()
    /// 补边用的模糊底：一张事先算好的静图，不是活体视频。
    /// 以前这里是第二个 AVPlayerLayer 加 CIGaussianBlur(42)：竖屏素材每帧都要对
    /// 一块比屏幕还大 12% 的区域重算一遍高斯模糊，是全 App 最贵的一笔开销，
    /// 也是「自己做的手机竖屏视频最卡」的直接原因。
    private let backdrop = CALayer()
    private let dim = CALayer()
    /// 用户微调的明暗叠层：始终盖在画面最上层，一层半透明纯色，零逐帧成本
    private let tint = CALayer()
    /// true = 铺满裁切；false = 完整显示 + 模糊补边
    private(set) var isFilled = true
    /// 模糊底准备好了没有。没准备好就整块不显示，免得先闪一块纯色。
    private var hasBackdrop = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        guard let root = layer else { return }
        root.backgroundColor = NSColor.black.cgColor
        root.masksToBounds = true

        // 普通图层放静图：零逐帧成本，靠 contentsGravity 铺满
        backdrop.contentsGravity = .resizeAspectFill
        backdrop.masksToBounds = true
        backdrop.isHidden = true
        root.addSublayer(backdrop)

        dim.backgroundColor = NSColor.black.withAlphaComponent(0.42).cgColor
        dim.isHidden = true
        root.addSublayer(dim)

        playerLayer.videoGravity = .resizeAspectFill
        root.addSublayer(playerLayer)

        tint.backgroundColor = NSColor.clear.cgColor
        root.addSublayer(tint)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// 视频原始尺寸已知后调用（尺寸只影响 isFilled，图层位置由 layoutLayers 统一处理）
    func apply(videoSize: CGSize) {
        layoutLayers()
        _ = videoSize
    }

    /// 补上预先模糊好的静图（图层只吃 CGImage，转一道更稳）
    func applyBackdrop(_ image: NSImage) {
        var rect = NSRect(x: 0, y: 0, width: image.size.width, height: image.size.height)
        guard let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return }
        backdrop.contents = cg
        hasBackdrop = true
        layoutLayers()
    }

    /// 按这台机器的负载调整压暗程度（重负载压得深些，用对比度弥补没有动态模糊）
    func applyDim(_ alpha: CGFloat) {
        dim.backgroundColor = NSColor.black.withAlphaComponent(alpha).cgColor
    }

    /// −1…1：正数叠白提亮、负数叠黑压暗。只用一层纯色，不碰解码链路
    func applyTint(_ value: CGFloat) {
        let v = min(1, max(-1, value))
        let alpha = CGFloat(abs(v)) * 0.35
        let paint: NSColor = v >= 0 ? .white : .black
        tint.backgroundColor = paint.withAlphaComponent(alpha).cgColor
    }

    /// true = 铺满（比例一致时用），false = 完整显示 + 模糊补边
    func setFilled(_ filled: Bool) {
        isFilled = filled
        layoutLayers()
    }

    var debugInfo: String {
        "filled=\(isFilled) backHidden=\(backdrop.isHidden) hasBack=\(hasBackdrop) front=\(playerLayer.frame.size)"
    }

    func layoutLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let b = bounds
        tint.frame = b
        if isFilled {
            playerLayer.frame = b
            backdrop.isHidden = true
            dim.isHidden = true
        } else {
            // 静图本身就铺满，不用再外扩躲边缘
            backdrop.frame = b
            dim.frame = b
            playerLayer.frame = b
            dim.isHidden = !hasBackdrop
            backdrop.isHidden = !hasBackdrop
        }
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        layoutLayers()
    }
}

// MARK: - 每台机器的每帧预算

/// 不写死任何一台机器的参数。只看两个数字：屏幕物理像素、素材像素。
/// 屏幕越大、素材越小（本来就在放大），补边模糊就越省力。
/// 换 5K、外接屏、手机竖屏素材都不用改代码，这里自己算。
struct RenderPlan {
    enum Load: String { case light, normal, heavy }
    let load: Load
    /// 补边静图的模糊半径
    let backdropRadius: Double
    /// 补边压暗程度
    let dimAlpha: CGFloat

    static func make(screen: NSScreen, videoSize: CGSize, screenCount: Int) -> RenderPlan {
        let scale = max(screen.backingScaleFactor, 1)
        let devicePixels = screen.frame.width * scale * screen.frame.height * scale
        let sourcePixels = max(videoSize.width * videoSize.height, 1)
        let upscale = devicePixels / sourcePixels

        var load: Load = .normal
        if devicePixels > 14_000_000 || screenCount > 1 {
            load = .heavy          // 5K / 6K / 多屏：每帧合成量大
        } else if devicePixels < 5_000_000 {
            load = .light
        }
        if upscale > 3 { load = .heavy }   // 小素材铺大屏，再叠一层模糊只是白烧算力

        switch load {
        case .light:  return RenderPlan(load: .light,  backdropRadius: 34, dimAlpha: 0.40)
        case .normal: return RenderPlan(load: .normal, backdropRadius: 26, dimAlpha: 0.44)
        case .heavy:  return RenderPlan(load: .heavy,  backdropRadius: 16, dimAlpha: 0.52)
        }
    }

    var debugText: String { "load=\(load.rawValue) radius=\(backdropRadius) dim=\(dimAlpha)" }
}

// MARK: - 补边的模糊静图

/// 取一帧 → 缩到 320px → 在小图上做高斯模糊 → 交给系统放大。
/// 在小图上模糊和在全屏上模糊差着几百倍的像素数，而结果反正都要被拉成一片雾。
/// 生成一次，之后播放期间零成本。
enum BackdropBlur {
    static func make(from video: URL, radius: Double, headers: [String: String] = [:],
                     completion: @escaping (NSImage?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let asset: AVURLAsset
            if headers.isEmpty {
                asset = AVURLAsset(url: video)
            } else {
                // 远端直链：没请求头就读不到画面，取帧会白跑一趟
                asset = AVURLAsset(url: video, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
            }
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 320, height: 320)
            gen.requestedTimeToleranceBefore = CMTime(seconds: 3, preferredTimescale: 600)
            gen.requestedTimeToleranceAfter = CMTime(seconds: 3, preferredTimescale: 600)
            let dur = CMTimeGetSeconds(asset.duration)
            let t = (dur.isFinite && dur > 1) ? dur * 0.33 : 0.5

            guard let cg = try? gen.copyCGImage(at: CMTime(seconds: t, preferredTimescale: 600),
                                                actualTime: nil) else {
                DispatchQueue.main.async { completion(nil) }
                return
            }

            let ci = CIImage(cgImage: cg)
            let blurred: CIImage
            if let f = CIFilter(name: "CIGaussianBlur",
                                parameters: [kCIInputImageKey: ci,
                                             kCIInputRadiusKey: radius]),
               let out = f.outputImage {
                blurred = out
            } else {
                blurred = ci
            }
            // 按原 extent 裁掉模糊外溢出来的透明边
            let ctx = CIContext(options: [.useSoftwareRenderer: false])
            let rect = CGRect(x: 0, y: 0, width: cg.width, height: cg.height)
            guard let out = ctx.createCGImage(blurred, from: rect) else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let img = NSImage(cgImage: out, size: NSSize(width: cg.width, height: cg.height))
            DispatchQueue.main.async { completion(img) }
        }
    }
}

// MARK: - 壁纸素材来源

enum Source {
    static let home = FileManager.default.homeDirectoryForCurrentUser

    /// 数据根目录。`VW_SUPPORT_DIR` 可以整体挪走——云服务联调时用它把壁纸库、
    /// 统计队列、install-id 全部关进临时目录，一点都碰不到真实用户在用的那份。
    static let support: URL = {
        if let p = ProcessInfo.processInfo.environment["VW_SUPPORT_DIR"] {
            let u = URL(fileURLWithPath: (p as NSString).expandingTildeInPath, isDirectory: true)
            try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
            return u
        }
        return home.appendingPathComponent("Library/Application Support/VideoWallpaper")
    }()

    static var libraryDir: URL {
        support.appendingPathComponent("wallpapers")
    }

    static var singleFile: URL {
        support.appendingPathComponent("wallpaper.mp4")
    }

    static let videoExts: Set<String> = ["mp4", "mov", "m4v"]

    /// 长按拖拽重排后的顺序（文件名数组）。没拖过就没有这个键，仍按文件名排。
    private static let orderKey = "VWTuning.libraryOrder"

    /// 把当前列表顺序写进偏好；下次 load / 重启都能保持用户排的顺序。
    /// 网页壁纸（dongweb://）没有文件名，不参与持久化排序——本次会话内重排仍有效，
    /// 重启后它们固定排在本地素材后面。
    static func saveOrder(_ urls: [URL]) {
        let names = urls.filter { $0.isFileURL }.map { $0.lastPathComponent }
        UserDefaults.standard.set(names, forKey: orderKey)
    }

    /// 按已存顺序排：认识的名字按存档走，新加进来的追加在后面（内部按文件名）。
    private static func applySavedOrder(_ list: [URL]) -> [URL] {
        guard let saved = UserDefaults.standard.array(forKey: orderKey) as? [String],
              !saved.isEmpty else { return list }
        let byName = Dictionary(uniqueKeysWithValues: list.map { ($0.lastPathComponent, $0) })
        var out: [URL] = []
        for name in saved {
            if let url = byName[name] { out.append(url) }
        }
        let seen = Set(out.map { $0.lastPathComponent })
        out.append(contentsOf: list.filter { !seen.contains($0.lastPathComponent) })
        return out
    }

    /// 优先读壁纸库（可放多个，默认按文件名；拖过之后按用户排的顺序轮播），库空时退回单个文件 / 内置素材
    static func load() -> [URL] {
        // 调试：临时指定单个素材（不影响壁纸库）
        if let p = ProcessInfo.processInfo.environment["VW_VIDEO"] {
            return [URL(fileURLWithPath: (p as NSString).expandingTildeInPath)]
        }
        var list: [URL] = []
        let fm = FileManager.default
        if let items = try? fm.contentsOfDirectory(at: libraryDir, includingPropertiesForKeys: nil) {
            list = applySavedOrder(items
                .filter { videoExts.contains($0.pathExtension.lowercased()) }
                // 转码中的临时文件（.vw-staging-*.mp4）不是素材：它在素材库外面，
                // 这里再挡一道，防止别处写错目录时把它当成正式壁纸收进来。
                .filter { !$0.lastPathComponent.hasPrefix(".vw-staging-") }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending })
        }
        // 网页 / 流媒体壁纸（dongweb://<id>）排在本地文件后面，暂不参与拖动重排
        list.append(contentsOf: WebStreams.virtualURLs())
        if list.isEmpty {
            if fm.fileExists(atPath: singleFile.path) {
                list = [singleFile]
            } else if let bundled = Bundle.main.url(forResource: "wallpaper", withExtension: "mp4") {
                list = [bundled]
            }
        }
        return list
    }
}

// MARK: - 缩略图（菜单里每条壁纸前面的小预览）

enum Thumbs {
    static var dir: URL {
        Source.home.appendingPathComponent("Library/Application Support/VideoWallpaper/thumbs")
    }

    static func file(for video: URL) -> URL {
        dir.appendingPathComponent(video.deletingPathExtension().lastPathComponent + ".png")
    }

    /// 有缓存就直接用；没有（或视频更新过）就现抽一帧存起来
    static func image(for video: URL) -> NSImage? {
        // 网页壁纸没有帧可抽：统一地球图标
        if !video.isFileURL {
            guard let img = WebThumb.icon() else { return nil }
            img.size = NSSize(width: 44, height: 44)
            return img
        }
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let out = file(for: video)

        let thumbDate = (try? fm.attributesOfItem(atPath: out.path))?[.modificationDate] as? Date
        let videoDate = (try? fm.attributesOfItem(atPath: video.path))?[.modificationDate] as? Date
        let needMake = (thumbDate == nil) || (videoDate != nil && thumbDate! < videoDate!)
        if needMake { generate(from: video, to: out) }

        guard let img = NSImage(contentsOf: out), img.size.height > 0 else { return nil }
        // 高度固定，宽度按原比例（菜单里不会被拉变形）
        let h: CGFloat = 44
        let w = min(img.size.width * (h / img.size.height), 90)
        img.size = NSSize(width: w, height: h)
        img.isTemplate = false
        return img
    }

    /// 取时长的 1/3 处画面当封面（避开片头转场）
    private static func generate(from video: URL, to out: URL) {
        let asset = AVURLAsset(url: video)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 256, height: 256)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 2, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)

        let dur = CMTimeGetSeconds(asset.duration)
        let t = (dur.isFinite && dur > 0.5) ? dur * 0.33 : 1.0
        guard let cg = try? gen.copyCGImage(at: CMTime(seconds: t, preferredTimescale: 600), actualTime: nil),
              let data = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
        else { return }
        try? data.write(to: out)
    }
}

// MARK: - App

/// 盖在菜单栏图标上的透明"猫须"：只负责报「鼠标进来了 / 出去了」，点击一律穿透。
/// 用子视图而不是直接给 NSStatusBarButton 加 tracking area——owner 是 NSView 时
/// 事件派发最稳，且 `hitTest` 返回 nil 不会改变按钮原有的点击行为。
final class HoverCatcher: NSView {
    var onEnter: (() -> Void)?
    var onExit: (() -> Void)?
    private var tracking: NSTrackingArea?

    /// 点击穿透：鼠标事件照常落到下面的状态栏按钮
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        // .inVisibleRect：按钮宽度随标题/角标变化时，热区自动跟随，不用手动改 frame
        let t = NSTrackingArea(rect: .zero,
                               options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    override func mouseEntered(with event: NSEvent) { onEnter?() }
    override func mouseExited(with event: NSEvent) { onExit?() }

    /// 实时算鼠标在不在图标上：比依赖 entered/exited 状态可靠
    /// （面板收起、菜单栏重排时 AppKit 可能漏发 exited）
    var isMouseInside: Bool {
        guard let win = window else { return false }
        return win.convertToScreen(convert(bounds, to: nil)).contains(NSEvent.mouseLocation)
    }
}

/// 兜底探针：某些系统状态下 NSStatusBarButton 里的子视图收不到 tracking 事件，
/// 再给按钮本身挂一份（owner 不是 NSView，用显式 selector 保证消息名对得上）。
private final class StatusHoverProbe: NSObject {
    var onEnter: (() -> Void)?
    var onExit: (() -> Void)?
    @objc(mouseEntered:) func entered(_ event: NSEvent) { onEnter?() }
    @objc(mouseExited:) func exited(_ event: NSEvent) { onExit?() }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var videos: [URL] = []
    /// 当前播放的是第几条；一变就记住，下次启动接着用
    private var index = 0 {
        didSet {
            guard index >= 0, index < videos.count else { return }
            let url = videos[index]
            // 网页壁纸的 lastPathComponent 是空的（host 才是 id），单独记
            let key = url.isFileURL ? url.lastPathComponent : url.absoluteString
            UserDefaults.standard.set(key, forKey: "currentWallpaperName")
            // 画面微调（倍速/循环片段/明暗）是按壁纸各存各的，切壁纸时要把当前作用域切过去，
            // 否则调一张会把别的也带成同一个值
            Tuning.currentWallpaperKey = Tuning.key(for: url)
        }
    }
    private var windows: [WallpaperWindow] = []
    /// 现在只有一路解码（多屏共用），留着数组是为了少改别处的遍历
    private var players: [AVQueuePlayer] = []
    private var loopers: [AVPlayerLooper] = []
    /// 桌面播放器的「重申静音」观察者（壁纸永远不该出声）
    private var itemObserver: NSObjectProtocol?
    /// 素材原始尺寸缓存：主线程只查这里，永远不读文件
    private var sizeCache: [URL: CGSize] = [:]
    private var sizeLoading: Set<URL> = []
    /// App Nap 抑制令牌，必须全程持有
    private var activityToken: NSObjectProtocol?

    /// 监听壁纸目录，外部（访达拖入、命令行拷贝）加进来的文件也能立刻出现在库里
    private var libWatcher: DispatchSourceFileSystemObject?
    private var libRescanWork: DispatchWorkItem?

    private var statusItem: NSStatusItem?

    /// 自动轮换：定时器 + 解锁/唤醒监听
    private var rotator: WallpaperRotator?

    // MARK: 悬停自动展开（少一次点击）
    /// 盖在菜单栏图标上的透明"猫须"：只收 mouseEntered/Exited，点击一律穿透给按钮
    private var hoverCatcher: HoverCatcher?
    /// 兜底探针（挂在按钮自身的 tracking area 上）
    private var hoverProbe: StatusHoverProbe?
    /// 进入图标后的延迟弹出任务：快速划过不弹，停住才弹
    private var hoverOpenWork: DispatchWorkItem?
    /// 面板展开期间轮询鼠标位置，离开图标+面板一小会儿就自动收起
    private var hoverCloseTimer: Timer?
    private var hoverLeaveSince: Date?
    /// 上一次是悬停自动弹出的时间：这个瞬间的点击别把它关掉
    private var hoverOpenedAt = Date.distantPast
    /// 双击后的静默期：这段时间内鼠标就算停在图标上也别再自动弹面板，
    /// 否则"双击打开壁纸库"和"悬停弹面板"会同时发生
    private var hoverSuppressUntil = Date.distantPast
    /// 上一次处理双击的时间：doubleAction 和 clickCount 两条通路都指向同一段逻辑，
    /// 用它做幂等，避免重复打开壁纸库
    private var lastDoubleHandled = Date.distantPast
    /// 上一次点击图标的时间：clickCount 不准时按间隔判双击
    private var lastStatusClickAt = Date.distantPast
    /// 桌面有没有被接管。**第一次装默认不接管**：下载完一打开就把别人的壁纸换掉太霸道，
    /// 得他自己点一张才算数（点过之后才记住这个开关）。
    private var isShowing: Bool = {
        let d = UserDefaults.standard
        return d.object(forKey: "wallpaperEnabled") == nil ? false : d.bool(forKey: "wallpaperEnabled")
    }()
    /// 还没有做过任何选择：装好第一次启动
    private var isFirstRun: Bool {
        UserDefaults.standard.object(forKey: "wallpaperEnabled") == nil
    }
    private var isPaused = false
    /// 自动暂停当前的原因（nil = 没在自动暂停）。只由 PlaybackPolicy 写：
    /// 恢复时只动「我们自己暂停的」那一次，不覆盖启用/关闭这类用户意图。
    private var autoPauseReason: PlaybackPolicy.Reason?
    /// 前台全屏 / 锁屏 / 低电量时只暂停 AVPlayer，不拆桌面窗口
    private let playbackPolicy = PlaybackPolicy()
    /// 只在设了循环片段时才同步读一次素材时长，读完缓存，默认设置下零开销
    private var durationCache: [URL: Double] = [:]

    private var libraryWC: LibraryWindowController?
    /// 壁纸库「打开时浮动、用户切走即降级」的监听句柄
    private var libraryLevelObservers: [NSObjectProtocol] = []
    /// 监听别的 App 被激活（NSWorkspace 的 center 和 default 不是同一个，要分开管）
    private var libraryWorkspaceObservers: [NSObjectProtocol] = []

    /// 调试开关：只看环境变量。
    /// 不要用「某个路径存在」来判断 —— 之前拿 /tmp/vw_level_test 当开关，
    /// 结果它恰好是个目录（旧测试的 support 目录），App 每次启动都进测试模式自动退出。
    private var libTestMode: Bool {
        ProcessInfo.processInfo.environment["VW_LIB_LEVEL_TEST"] != nil
    }

    /// 调试用：把层级变化写到 /tmp/vw_level.log（open 启动时 stdout 看不到）
    private func levelLog(_ s: String) {
        guard libTestMode else { return }
        let line = "[level] \(s)\n"
        let url = URL(fileURLWithPath: "/tmp/vw_level.log")
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(Data(line.utf8))
            try? h.close()
        } else {
            try? line.write(to: url, atomically: true, encoding: .utf8)
        }
    }
    /// 这条导入是从哪儿来的：只用来算埋点（来源站名 + 耗时），不进任何日志文本
    enum ImportOrigin {
        case local(started: Date)
        case link(provider: String, started: Date)

        var startedAt: Date {
            switch self {
            case .local(let d), .link(_, let d): return d
            }
        }
    }
    private var importQueue: [(url: URL, background: Bool, origin: ImportOrigin)] = []
    private var isImporting = false
    /// 当前正在跑的下载器 / 转码器：用户点「取消」要靠它俩把进程杀掉
    private var activeDownloader: Downloader?
    private var activeTranscoder: Transcoder?
    /// 用户点过取消：后续回调一律静默收摊，不再往桌面顶新壁纸
    private var importCancelled = false

    // MARK: 暂停现场（「暂停 → 继续 / 删除」要靠它把断点接上）

    private enum ImportStage { case download, transcode }
    private var importPaused = false
    private var pausedStage: ImportStage = .download
    private var pausedProgress: Double = 0
    /// 当前阶段的进度（下载 %），暂停时记下来显示给用户
    private var currentStageProgress: Double = 0
    /// 续传需要：链接 + 同一个下载目录（yt-dlp 靠目录里的 .part 找断点）
    private var pausedLink: String?
    private var pausedTmpDir: URL?
    /// 转码阶段暂停：记着待转的源文件，继续时从头再转
    private var pausedSourceFile: URL?
    private var pausedOrigin: ImportOrigin?
    private var pausedBackground = false
    private var isDownloading = false
    private var menuPanel: MenuPanelController?
    private var playTimer: Timer?
    private var lastTick = Date()
    /// 有新版本时挂在图标的提示上（非阻断）
    private var updateHint = ""

    private var launchAgentURL: URL {
        Source.home.appendingPathComponent("Library/LaunchAgents/com.zhanghangshuo.videowallpaper.plist")
    }

    private var isAutostartEnabled: Bool {
        FileManager.default.fileExists(atPath: launchAgentURL.path)
    }

    /// 锁屏是否跟随壁纸（默认开）
    private var syncLockScreen: Bool = {
        let d = UserDefaults.standard
        return d.object(forKey: "syncLockScreen") == nil ? true : d.bool(forKey: "syncLockScreen")
    }()

    private func pushLockScreen() {
        guard syncLockScreen, let video = currentVideo else { return }
        // 网页壁纸没有本地视频帧可抽，锁屏静帧先跳过
        guard video.isFileURL else { return }
        // 动态锁屏开启时：把视频交给扩展由系统在锁屏播放。
        // 这里绝不能再去 setDesktopImageURL —— 那会把用户在系统设置里
        // 选中的扩展壁纸换成静态帧，锁屏立刻失效。
        // 但扩展不在包里（轻量构建）时必须走静态帧，否则锁屏会退回系统默认壁纸。
        // 覆盖系统壁纸之前先把它记下来，关壁纸时好还回去
        LockScreen.rememberOriginalIfNeeded()
        if DynamicLockScreen.isEnabled, DynamicLockScreen.extensionAvailable {
            DynamicLockScreen.deploy(video: video)
            DynamicLockScreen.notifyLibraryChanged()
            return
        }
        LockScreen.apply(video: video)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // App Nap 会把「看不见的后台 App」的提交推迟到下一个合并唤醒点。
        // 纯菜单栏 + 桌面层窗口 + 从不成为活跃 App，正好踩中这一条：
        // 表现就是画面隔一两秒停住，然后一下跳到正确位置。必须全程持有，不能只在播放时拿。
        // 注意用 AllowingIdleSystemSleep：要的是「别把我当闲置 App 降权」，
        // 不是「别让 Mac 睡觉」—— 一个壁纸 App 拦住系统睡眠是不能接受的。
        activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .automaticTerminationDisabled],
            reason: "Dòng 正在渲染动态壁纸"
        )

        // 调试用：VW_APPEARANCE=dark|light 强制外观，方便截图比对两种模式下的底色
        if let want = ProcessInfo.processInfo.environment["VW_APPEARANCE"] {
            NSApp.appearance = NSAppearance(named: want == "dark" ? .darkAqua : .aqua)
        }

        // 起来就开始记帧健康：只记数字，一分钟落一行，成本近似为零
        FrameHealth.shared.start()
        NotificationCenter.default.addObserver(self, selector: #selector(tuningChanged(_:)),
                                               name: Tuning.changed, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(regenerateWithTuning),
                                               name: Tuning.regenerateRequested, object: nil)
        // 调试用：VW_PRESETS_TEST=/tmp/xxx 把包内默认壁纸导到指定目录看结果（验证用）
        if let testDir = ProcessInfo.processInfo.environment["VW_PRESETS_TEST"] {
            let dst = URL(fileURLWithPath: testDir)
            try? FileManager.default.removeItem(at: dst)
            let n = Presets.installIfNeeded(into: dst)
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: testDir)) ?? [])
                .sorted().joined(separator: " | ")
            print("[presets] imported=\(n)\n\(names)")
            exit(0)
        }

        // 随包分发的默认壁纸：第一次启动搬进用户的库。搬过（有标记）就不再动，
        // 用户后来删掉的也就不会自己长回来。
        _ = Presets.installIfNeeded()
        videos = Source.load()
        // 恢复上次选中的那条（按文件名记，删了或改名就退回第一条）
        if let name = UserDefaults.standard.string(forKey: "currentWallpaperName"),
           let i = videos.firstIndex(where: {
               $0.isFileURL ? $0.lastPathComponent == name : $0.absoluteString == name
           }) {
            index = i
        }
        // 兜底：恢复失败或本来就是第 0 条时 index 不会变化、didSet 不触发，
        // 这里显式定一次作用域，免得刚启动调倍速写到"没有壁纸"的全局槽里。
        if videos.indices.contains(index) {
            Tuning.currentWallpaperKey = Tuning.key(for: videos[index])
        }

        // 调试用：VW_RENAME_TEST=新名字 在隔离 support 目录里跑一遍改名，打印前后状态后退出
        if let newName = ProcessInfo.processInfo.environment["VW_RENAME_TEST"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self else { return }
                let ud = UserDefaults.standard
                // 备份真实偏好：测试进程和真实 App 共用同一个 UserDefaults 域，
                // 不还原的话会把用户的壁纸顺序/当前壁纸写坏
                let oldOrder = ud.array(forKey: "VWTuning.libraryOrder")
                let oldCurrent = ud.string(forKey: "currentWallpaperName")

                // 按文件名前缀定位，别用固定下标（顺序存档会让下标跟磁盘排序不一致）
                let key = ProcessInfo.processInfo.environment["VW_RENAME_KEY"] ?? "01-老名字"
                guard let i = self.videos.firstIndex(where: { $0.lastPathComponent.hasPrefix(key) }) else {
                    print("[rename-test] target not found: \(key)")
                    exit(1)
                }
                let before = self.videos.map { $0.lastPathComponent }
                let ok = self.libraryRename(index: i, to: newName)
                let after = self.videos.map { $0.lastPathComponent }
                let disk = ((try? FileManager.default.contentsOfDirectory(atPath: Source.libraryDir.path)) ?? []).sorted()
                let order = ud.array(forKey: "VWTuning.libraryOrder") as? [String] ?? []
                print("[rename-test] ok=\(ok)")
                print("[rename-test] before=\(before)")
                print("[rename-test] after=\(after)")
                print("[rename-test] disk=\(disk)")
                print("[rename-test] order=\(order)")
                print("[rename-test] current=\(ud.string(forKey: "currentWallpaperName") ?? "nil")")

                // 还原
                if let oldOrder { ud.set(oldOrder, forKey: "VWTuning.libraryOrder") }
                else { ud.removeObject(forKey: "VWTuning.libraryOrder") }
                if let oldCurrent { ud.set(oldCurrent, forKey: "currentWallpaperName") }
                else { ud.removeObject(forKey: "currentWallpaperName") }
                exit(0)
            }
        }

        // 账号同步：登录过就在启动时拉一次云端清单（换设备打开即见自己的壁纸）。
        // 同步自己下载/删除文件后发 libraryDidChange，这里负责重读磁盘并刷新界面。
        NotificationCenter.default.addObserver(self, selector: #selector(syncChangedLibrary),
                                               name: SyncCenter.libraryDidChange, object: nil)
        SyncCenter.shared.startIfLoggedIn()

        // 预热素材尺寸：换壁纸时就不用再等读文件，主线程也不会被卡住
        let warmUp = videos.filter { $0.isFileURL }   // 网页壁纸没有本地帧可预热
        DispatchQueue.global(qos: .utility).async { [weak self] in
            for u in warmUp {
                let asset = AVURLAsset(url: u)
                var size = CGSize.zero
                if let t = asset.tracks(withMediaType: .video).first {
                    let s = t.naturalSize.applying(t.preferredTransform)
                    size = CGSize(width: abs(s.width), height: abs(s.height))
                }
                DispatchQueue.main.async { self?.sizeCache[u] = size }
            }
        }

        // 调试用：VW_DUMP_MENU=1 时把菜单结构打到标准输出后退出（无屏幕录制权限时验证菜单用）
        if ProcessInfo.processInfo.environment["VW_DUMP_MENU"] != nil {
            func dump(_ menu: NSMenu, _ indent: String) {
                for it in menu.items {
                    if it.isSeparatorItem {
                        print(indent + "————————————")
                        continue
                    }
                    let mark = it.state == .on ? "✓ " : "   "
                    let pic = it.image == nil ? "" : "[图] "
                    print(indent + "\(mark)\(pic)\(it.title)\(it.isEnabled ? "" : "   [灰]")")
                    if let s = it.submenu { dump(s, indent + "    ") }
                }
            }
            dump(buildMenu(), "")
            exit(0)
        }

        buildStatusItem()
        // 自动暂停策略：条件命中只停播放器、不拆桌面窗口；解除后原地续播。
        // isActive 跟着「是否接管桌面」走：没接管时一条规则都不会触发。
        playbackPolicy.isActive = { [weak self] in self?.isShowing ?? false }
        playbackPolicy.onPause = { [weak self] reason in self?.applyAutoPause(reason) }
        playbackPolicy.onResume = { [weak self] in self?.applyAutoResume() }
        playbackPolicy.start()
        startPlayTimer()
        startLibraryWatcher()

        // 不弹任何欢迎窗：第一次启动也直接用，桌面该怎么显示就怎么显示。
        // 没有壁纸的话把库拉起来，那里能拖视频、贴链接。
        UserDefaults.standard.set(true, forKey: "onboarded")
        // 只有他自己挑过（或开过）才去接管桌面；第一次装就静静待在菜单栏，
        // 原来那张壁纸一点都不动。
        if isShowing {
            rebuild()
            pushLockScreen()
            // 兜底再推一次：启动瞬间抽帧可能还没完成（尤其刚清过缓存），或者系统壁纸
            // 设置异步生效、被上一次的老值盖掉。等播放器与帧都就绪后再对齐一次，
            // 确保锁屏一定等于当前这张壁纸——这是「锁屏跟桌面不一致」的最后一道保险
            // （2026-12-09 实测遇到过启动后锁屏停留在旧图、甚至指向已删除文件的情况）。
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                guard let self, self.isShowing else { return }
                self.pushLockScreen()
            }
        }

        // 自动轮换：启动时那一次等桌面窗口搭好再切，避免跟初始化抢着重建播放
        let rot = WallpaperRotator()
        rot.onRotate = { [weak self] source in self?.rotateWallpaper(source: source) }
        rot.start()
        rotator = rot
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak rot] in
            rot?.fireLaunchIfNeeded()
        }

        // 调试用：VW_RIGHT_TEST=1 验证「右键前把悬停面板收掉」
        if ProcessInfo.processInfo.environment["VW_RIGHT_TEST"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self, let button = self.statusItem?.button else { return }
                self.openPanelByHover(button)
                let beforeShown = self.menuPanel?.isShown ?? false
                self.prepareForContextMenu()
                let afterShown = self.menuPanel?.isShown ?? false
                let suppressed = Date() < self.hoverSuppressUntil
                print("[right-test] beforePanel=\(beforeShown) afterPanel=\(afterShown) "
                      + "suppressed=\(suppressed)")
                exit(0)
            }
        }

        // 调试用：VW_DBL_TEST=1 复现「先悬停弹出面板、再双击」的真实顺序
        if ProcessInfo.processInfo.environment["VW_DBL_TEST"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self, let button = self.statusItem?.button else { return }
                // ① 悬停把面板弹出来
                self.openPanelByHover(button)
                let beforeShown = self.menuPanel?.isShown ?? false
                // ② 等过 0.7s 的悬停冷却，模拟用户看了一会儿面板才双击
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                    guard let self else { return }
                    // ③ 连点两下（currentEvent 为 nil，走间隔判定）
                    self.statusClicked(button)
                    self.statusClicked(button)
                    let suppressed = Date() < self.hoverSuppressUntil
                    // ④ 等面板收起动画走完，确认最终是关的
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                        guard let self else { return }
                        let afterShown = self.menuPanel?.isShown ?? false
                        print("[dbl-test] beforePanel=\(beforeShown) afterPanel=\(afterShown) "
                              + "suppressed=\(suppressed)")
                        exit(0)
                    }
                }
            }
        }

        // 调试用：VW_ROTATE_TEST=1 自检轮换的偏好读写与「下一张」算法后退出（不碰桌面）
        if ProcessInfo.processInfo.environment["VW_ROTATE_TEST"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.runRotationSelfTest()
            }
        }

        let firstPick = isFirstRun
        // 壁纸库是空的就直接把窗口拉起来，让人知道下一步该干嘛
        // --library：升级后重新拉起时顺手把库打开
        // VW_NO_UI=1：无人值守的联调，别往屏幕上弹窗
        let quietUI = ProcessInfo.processInfo.environment["VW_NO_UI"] != nil
        if !quietUI, videos.isEmpty || ProcessInfo.processInfo.arguments.contains("--library") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.showLibrary() }
        } else if !quietUI, firstPick {
            // 第一次装：把小面板弹出来让他挑一张 —— 挑了才换，不挑就一直是他原来的壁纸
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                guard self.menuPanel?.isShown != true, let b = self.statusItem?.button else { return }
                self.togglePanel(b)
            }
        }

        // 调试用：VW_PANEL_SHOT=/tmp/panel.png 弹出面板并画成图片后退出
        if let path = ProcessInfo.processInfo.environment["VW_PANEL_SHOT"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                if let button = self.statusItem?.button { self.togglePanel(button) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                    if let v = ProcessInfo.processInfo.environment["VW_PANEL_STRIP"], let d = Double(v) {
                        self.menuPanel?.debugScroll(CGFloat(d))
                    }
                    // 调试用：VW_PANEL_HOVER=3 把某张缩略图钉成悬停态，核对描边
                    if let v = ProcessInfo.processInfo.environment["VW_PANEL_HOVER"], let i = Int(v) {
                        self.menuPanel?.body.debugHover(i)
                    }
                    // 调试用：VW_PANEL_PICK=2 模拟点一张壁纸，验证切换后面板还在
                    if let v = ProcessInfo.processInfo.environment["VW_PANEL_PICK"], let i = Int(v) {
                        self.selectWallpaper(index: i)
                        print("[panel] picked=\(i) visible=\(self.menuPanel?.isShown == true)")
                    }
                    // 调试用：VW_PANEL_LINK_TEST=xxx 把文字塞进右上角链接框并回车
                    if let v = ProcessInfo.processInfo.environment["VW_PANEL_LINK_TEST"] {
                        self.menuPanel?.body.debugSubmitLink(v)
                        print("[panel] link-test=\(v)")
                    }
                    // 调试用：VW_PANEL_BUSY=42 把链接框钉成 42% 的后台生成态，核对进度条
                    if let v = ProcessInfo.processInfo.environment["VW_PANEL_BUSY"],
                       let pct = Double(v) {
                        self.menuPanel?.showImportProgress(
                            "正在优化 wm.mp4（\(Int(pct))%）", progress: pct / 100)
                    }
                    // 调试用：VW_PANEL_FOCUS=1 聚焦链接框，确认键盘焦点落在输入框上
                    let focusTest = ProcessInfo.processInfo.environment["VW_PANEL_FOCUS"] != nil
                    if focusTest {
                        self.menuPanel?.body.debugFocusLink()
                    }
                    let finish = {
                        self.menuPanel?.snapshot(to: path)
                        exit(0)
                    }
                    // 聚焦是异步的，等激活落定再截图退出
                    if focusTest {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: finish)
                    } else {
                        finish()
                    }
                }
            }
        }

        // 调试用：VW_SWAY_DUMP=/tmp/sway 把菜单栏果冻的摇摆帧导成 PNG 后退出
        if let dir = ProcessInfo.processInfo.environment["VW_SWAY_DUMP"] {
            MenuBarSway.shared.dumpFrames(to: dir)
            exit(0)
        }

        // 调试用：VW_FILL_DEMO=0.5 让菜单栏果冻停在某个填充进度（核对水位和描边）
        if let v = ProcessInfo.processInfo.environment["VW_FILL_DEMO"], let p = Double(v) {
            MenuBarSway.shared.setProgress(p)
        }

        // 调试用：VW_SWAY_TEST=1 跑 1.2 秒，回报果冻轮播了几帧
        if ProcessInfo.processInfo.environment["VW_SWAY_TEST"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                let img = self.statusItem?.button?.image
                print("[sway] ticks=\(MenuBarSway.shared.tickCount) "
                      + "image=\(img?.size ?? .zero) alpha=\(self.statusItem?.button?.alphaValue ?? -1)")
                exit(0)
            }
        }

        // 调试用：VW_SHOW_LIBRARY=1 启动时直接打开设置窗口
        if ProcessInfo.processInfo.environment["VW_SHOW_LIBRARY"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.showLibrary() }
        }

        // 调试用：VW_WINDOW_SHOT=/tmp/w.png 把整个壁纸库窗口拍下来后退出
        if let path = ProcessInfo.processInfo.environment["VW_WINDOW_SHOT"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                if self.libraryWC == nil { self.showLibrary() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    self.libraryWC?.debugSnapshotWindow(to: path)
                    exit(0)
                }
            }
        }

        // 调试用：VW_WINDOW_SHOT=/tmp/w.png 把整个壁纸库窗口拍下来后退出
        if let path = ProcessInfo.processInfo.environment["VW_WINDOW_SHOT"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                if self.libraryWC == nil { self.showLibrary() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    self.libraryWC?.debugSnapshotWindow(to: path)
                    exit(0)
                }
            }
        }

        // 调试用：VW_LIB_LEVEL_TEST=1 打开壁纸库，打印窗口层级变化后退出
        // 期望 immediate=3(.floating) → after=0(.normal)，证明「打开瞬间在最前、随后回到普通层级」
        if libTestMode {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self else { return }
                if self.libraryWC == nil { self.showLibrary() }
                let immediate = self.libraryWC?.window?.level.rawValue ?? -999
                self.levelLog("immediate=\(immediate)")
                // 停留 3 秒不切走：应该一直保持浮动（不能被定时器降级）
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                    let stayed = self?.libraryWC?.window?.level.rawValue ?? -999
                    self?.levelLog("afterStay3s=\(stayed)")
                    // 模拟用户切到别的 App
                    NSApp.deactivate()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                        let afterDeactivate = self?.libraryWC?.window?.level.rawValue ?? -999
                        self?.levelLog("afterDeactivate=\(afterDeactivate)")
                        exit(0)
                    }
                }
            }
        }

        // 调试用：VW_MODE_TEST=pro|minimal 强制切换激活策略（不写偏好），验证 Dock 图标出现/消失
        if let m = ProcessInfo.processInfo.environment["VW_MODE_TEST"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                NSApp.setActivationPolicy(m == "pro" ? .regular : .accessory)
                print("[mode] forced=\(m) policy=\(NSApp.activationPolicy().rawValue)")
            }
        }

        // 调试用：VW_DOCK_MENU_TEST=1 打印 Dock 右键菜单项后退出
        if ProcessInfo.processInfo.environment["VW_DOCK_MENU_TEST"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self else { return }
                let menu = self.applicationDockMenu(NSApp)
                for item in menu?.items ?? [] {
                    if item.isSeparatorItem { print("[dockmenu] ---"); continue }
                    print("[dockmenu] \(item.title) enabled=\(item.isEnabled) "
                          + "action=\(item.action.map(NSStringFromSelector) ?? "nil")")
                }
                print("[dockmenu] videos=\(self.videos.count) index=\(self.index)")
                exit(0)
            }
        }

        // 调试用：VW_SYNC_ONCE=1 启动同步跑完就打印结果退出（端到端联调用）
        if ProcessInfo.processInfo.environment["VW_SYNC_ONCE"] != nil {
            var started = false
            _ = NotificationCenter.default.addObserver(forName: SyncCenter.changed, object: nil,
                                                       queue: .main) { _ in
                let st = SyncCenter.shared.status
                if st.isBusy { started = true; return }
                if started {
                    print("[sync] \(st.text) \(SyncCenter.shared.lastReport?.summary ?? "")")
                    exit(0)
                }
            }
        }

        // 调试用：VW_HITTEST=1 启动后打印底栏各点的命中视图
        if ProcessInfo.processInfo.environment["VW_HITTEST"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                if self.libraryWC == nil { self.showLibrary() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    self.libraryWC?.debugHitTest()
                    exit(0)
                }
            }
        }

        // 调试用：VW_CLICK_TEST=1 在头像位置合成一次点击，看会不会误切壁纸
        if ProcessInfo.processInfo.environment["VW_CLICK_TEST"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                if self.libraryWC == nil { self.showLibrary() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    print("[click] before index=\(self.index) videos=\(self.videos.count)")
                    self.libraryWC?.debugSyntheticClick()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                        print("[click] after index=\(self.index)")
                        exit(0)
                    }
                }
            }
        }

        // 调试用：VW_LOGIN_TEST=email|password 走一遍真实登录，观察是否自动开始同步
        if let spec = ProcessInfo.processInfo.environment["VW_LOGIN_TEST"] {
            let parts = spec.split(separator: "|", maxSplits: 1).map(String.init)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                guard parts.count == 2 else { print("[login] 参数不对"); exit(0) }
                let r = AccountAPI.login(email: parts[0], password: parts[1])
                switch r {
                case let .success(session):
                    print("[login] 登录成功，调用 signIn")
                    SyncCenter.shared.signIn(session)
                    for i in 1...6 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 2) {
                            print("[login] +\(i * 2)s status=\(SyncCenter.shared.status.text) busy=\(SyncCenter.shared.status.isBusy)")
                        }
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 14) { exit(0) }
                case let .failure(e):
                    print("[login] 失败：\(e.localizedDescription)")
                    exit(0)
                }
            }
        }

        // 调试用：VW_ACCOUNT_OPEN=1 启动后直接把账号窗口打开（不退出，用来量内存/肉眼核对）
        if ProcessInfo.processInfo.environment["VW_ACCOUNT_OPEN"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                if self.libraryWC == nil { self.showLibrary() }
                self.libraryWC?.debugOpenAccount()
            }
        }

        // 调试用：VW_ACCOUNT_SHOT=/tmp/account.png 把账号窗口拍成图后退出。
        // 配 VW_ACCOUNT_PAGE=auth|profile|edit|password 指定停在哪个页面。
        if let path = ProcessInfo.processInfo.environment["VW_ACCOUNT_SHOT"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                if self.libraryWC == nil { self.showLibrary() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    if let panel = self.libraryWC?.debugOpenAccountForShot() {
                        if ProcessInfo.processInfo.environment["VW_ACCOUNT_RENAME"] != nil {
                            panel.page.debugBeginRename()
                        }
                        if ProcessInfo.processInfo.environment["VW_ACCOUNT_HOVER"] != nil {
                            panel.page.debugShowHover()
                        }
                        if ProcessInfo.processInfo.environment["VW_ACCOUNT_HITTEST"] != nil {
                            panel.page.debugAvatarHitTest()
                        }
                        if ProcessInfo.processInfo.environment["VW_ACCOUNT_CLICK"] != nil {
                            panel.page.debugClickAvatar()
                        }
                        if let want = ProcessInfo.processInfo.environment["VW_RENAME_E2E"] {
                            panel.page.debugRenameEndToEnd(want)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                                print("[rename] 服务端资料现在 = \(SyncCenter.shared.profile?.displayName ?? "nil")")
                                exit(0)
                            }
                            return
                        }
                        if let want = ProcessInfo.processInfo.environment["VW_RENAME_E2E"] {
                            panel.page.debugRenameEndToEnd(want)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                                print("[rename] 服务端资料现在 = \(SyncCenter.shared.profile?.displayName ?? "nil")")
                                exit(0)
                            }
                            return
                        }
                        if ProcessInfo.processInfo.environment["VW_ACCOUNT_PENCIL"] != nil {
                            NSApp.activate(ignoringOtherApps: true)
                            self.libraryWC?.window?.makeKeyAndOrderFront(nil)
                            panel.page.debugClickPencil()
                            print("[rename] 已合成点击铅笔")
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                                print("[rename] 0.6s 后 " + panel.page.debugRenameState())
                                panel.debugSnapshot(to: path)
                                exit(0)
                            }
                            return
                        }
                        if ProcessInfo.processInfo.environment["VW_ACCOUNT_MOVEHOVER"] != nil {
                            NSApp.activate(ignoringOtherApps: true)
                            panel.page.debugMoveMouseToName()
                            // 给悬停动画留点时间，再让下面的截图流程继续
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                                panel.debugSnapshot(to: path)
                                exit(0)
                            }
                            return
                        }
                        if ProcessInfo.processInfo.environment["VW_ACCOUNT_HITTEST"] != nil {
                            panel.page.debugAvatarHitTest()
                        }
                        if ProcessInfo.processInfo.environment["VW_ACCOUNT_HOVER"] != nil {
                            panel.page.debugShowHover()
                        }
                        panel.debugSnapshot(to: path)
                        print("[account] panel size=\(panel.bounds.size) content=\(panel.contentHeight)")
                    }
                    exit(0)
                }
            }
        }

        // 调试用：VW_SETTINGS_SHOT=/tmp/settings.png 把设置弹层渲染成图片后退出
        if let path = ProcessInfo.processInfo.environment["VW_SETTINGS_SHOT"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                if self.libraryWC == nil { self.showLibrary() }
                self.libraryWC?.debugSnapshotSettings(to: path)
                exit(0)
            }
        }

        // 调试用：VW_TUNE_SHOT=/tmp/tune.png 把「画面微调」弹层渲染成图片后退出
        if let path = ProcessInfo.processInfo.environment["VW_TUNE_SHOT"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                if self.libraryWC == nil { self.showLibrary() }
                self.libraryWC?.debugSnapshotTuning(to: path)
                exit(0)
            }
        }

        // 调试用：VW_IMPORT_TEST=/path/a.mp4 拿一个本地视频走一遍后台导入（不联网、不弹窗），
        // 核对"只入库、不换壁纸"这条逻辑
        if let p = ProcessInfo.processInfo.environment["VW_IMPORT_TEST"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                print("[import-test] before name=\(self.currentName) showing=\(self.isShowing) "
                      + "windows=\(self.windows.count) videos=\(self.videos.count)")
                self.importFiles([URL(fileURLWithPath: p)], background: true)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 25) {
                print("[import-test] after name=\(self.currentName) showing=\(self.isShowing) "
                      + "windows=\(self.windows.count) videos=\(self.videos.count)")
                exit(0)
            }
        }

        // 调试用：VW_PREVIEW_TEST=<链接> 走一遍「秒播放」全流程，每一步都打出来
        // （贴链接 → 直链解析 → 桌面换成预览 → 下载 → 处理 → 换上正式壁纸）
        if let raw = ProcessInfo.processInfo.environment["VW_PREVIEW_TEST"], raw.isEmpty == false {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                print("[preview-test] 开始 link=\(raw)")
                if !self.isShowing { self.setEnabled(true, via: "onboarding") }
                self.importLink(raw, background: true)
            }
            for (label, delay) in [("3秒", 3.0), ("8秒", 8.0), ("15秒", 15.0),
                                   ("25秒", 25.0), ("45秒", 45.0), ("70秒", 70.0),
                                   ("100秒", 100.0), ("135秒", 135.0), ("170秒", 170.0),
                                   ("205秒", 205.0), ("240秒", 240.0)] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    let t = self.players.first.map { String(format: "%.1f", CMTimeGetSeconds($0.currentTime())) } ?? "-"
                    print("[preview-test] \(label) 预览=\(self.previewSource != nil) "
                          + "接管=\(self.previewOwnsDesktop) 窗口=\(self.windows.count) "
                          + "正在播=\(self.currentName) 播放头=\(t) 素材=\(self.videos.count)")
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 250) {
                print("[preview-test] 结束 预览=\(self.previewSource != nil) 正在播=\(self.currentName)")
                exit(0)
            }
        }

        // 调试用：VW_PREVIEW_FAKE_IMPORT=<本地mp4> —— 不走网络，直接拿一个本地文件
        // 当作「已经处理好的成片」，验证「预览 → 自动换成正式壁纸 → 位置接续」这段收尾。
        // 收尾逻辑跟网络无关，单独拆出来测才不受 CDN / bot 验证的干扰。
        if let fake = ProcessInfo.processInfo.environment["VW_PREVIEW_FAKE_IMPORT"], fake.isEmpty == false {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                print("[preview-test] 假导入开始 file=\((fake as NSString).lastPathComponent)")
                if !self.isShowing { self.setEnabled(true, via: "onboarding") }
                // 假装直链已经解析好了：直接进入预览准备
                let url = URL(fileURLWithPath: (fake as NSString).expandingTildeInPath)
                let src = PreviewSource(url: url, headers: [:])
                self.beginPreview(src)
            }
            for (label, delay) in [("2秒", 2.0), ("5秒", 5.0), ("10秒", 10.0),
                                   ("20秒", 20.0), ("35秒", 35.0)] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    let t = self.players.first.map { String(format: "%.1f", CMTimeGetSeconds($0.currentTime())) } ?? "-"
                    print("[preview-test] \(label) 预览=\(self.previewSource != nil) "
                          + "接管=\(self.previewOwnsDesktop) 窗口=\(self.windows.count) "
                          + "正在播=\(self.currentName) 播放头=\(t) 素材=\(self.videos.count)")
                }
            }
            // 12 秒时模拟「下载转码完成」：把本地文件当作成片塞进库，走真正的收尾路径
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) {
                let url = URL(fileURLWithPath: (fake as NSString).expandingTildeInPath)
                self.videos = Source.load()
                print("[preview-test] 模拟导入完成：out=\(url.lastPathComponent) videos=\(self.videos.count)")
                if self.previewOwnsDesktop || self.previewPending {
                    let ratio = self.capturePreviewRatio()
                    print("[preview-test] 收尾：ratio=\(ratio.map { String(format: "%.3f", $0) } ?? "nil")")
                    self.endPreview(finalVideo: nil, restoreIndex: false)
                    self.applyFinalWallpaper(url, startRatio: ratio)
                    print("[preview-test] 收尾后：预览=\(self.previewSource != nil) idx=\(self.index) 播=\(self.currentName)")
                } else {
                    print("[preview-test] 收尾条件不满足：owns=\(self.previewOwnsDesktop) pending=\(self.previewPending)")
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 40) {
                let t = self.players.first.map { String(format: "%.1f", CMTimeGetSeconds($0.currentTime())) } ?? "-"
                print("[preview-test] 结束 预览=\(self.previewSource != nil) 正在播=\(self.currentName) 播放头=\(t)")
                exit(0)
            }
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        // 匿名使用统计：只记「装了多少台、用了什么功能」，不含文件名和链接内容
        Analytics.shared.wipeIfDisabled()
        Analytics.shared.start()

        // 自动更新：状态变化只点亮角标、刷新主页卡片，不再弹窗打断用户
        Updater.shared.onState = { [weak self] st in self?.updateStateChanged(st) }
        Updater.shared.start()
    }

    // MARK: 自动更新

    private func updateStateChanged(_ state: Updater.State) {
        // 有货就点亮菜单栏角标，并在壁纸库右上角那条胶囊里说进度
        updateStatusItem()
        switch state {
        case .downloading(_, let p):
            libraryWC?.setBusy(true, progress: p, text: "正在下载新版本（\(Int(p * 100))%）…")
        case .ready(let r, _):
            libraryWC?.setBusy(false, progress: 1,
                               text: "\(r.displayName) 已下载，把 Dòng 拖进「应用程序」")
        case .installing(let r):
            libraryWC?.setBusy(true, progress: 1,
                               text: "正在装 \(r.displayName)…装好会自动重开")
        case .failed(let msg):
            libraryWC?.setBusy(false, progress: 0, text: msg)
        case .available(let r):
            // 非阻断：菜单栏点一个小圆点，主页「消息」卡片里显示详情让人自己点
            updateHint = "新版本 \(r.displayName) 可用（点底栏头像 → 个人主页查看）"
            if r.isSnoozed { updateHint = "" }
            print("[update] available \(r.displayName) build=\(r.build)")
            // 调试用：VW_UPDATE_DOWNLOAD=1 拿到版本就自动下，验证 SHA256 与重试
            if ProcessInfo.processInfo.environment["VW_UPDATE_DOWNLOAD"] != nil {
                Updater.shared.download(r)
            }
        default:
            break
        }
    }

    // 更新提醒不放 NSAlert：会抢走用户正在做的事。统一走菜单栏角标 +
    // 底栏头像角标 + 个人主页里的「新版本」卡片，用户什么时候看、什么时候点。

    /// 从 Finder / Launchpad 双击已运行的 Dòng：它是 LSUIElement，没有 Dock 图标，
    /// 系统只会激活已有进程、不给任何窗口，用户看到的就是「双击完全没反应」。
    /// 这里主动把壁纸库拉出来，让双击一定有一个明确的去处。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag || libraryWC?.window?.isVisible != true {
            showLibrary()
        }
        return true
    }

    /// Dock 图标右键菜单：不用先打开壁纸库就能快速换一张 / 回到库
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let next = NSMenuItem(title: "下一张壁纸", action: #selector(nextWallpaperFromDock),
                              keyEquivalent: "")
        next.target = self
        next.isEnabled = videos.count > 1
        menu.addItem(next)
        menu.addItem(.separator())
        let open = NSMenuItem(title: "打开壁纸库", action: #selector(showLibrary),
                              keyEquivalent: "")
        open.target = self
        menu.addItem(open)
        return menu
    }

    /// 「下一张壁纸」固定按顺序走，不跟随用户设置的随机轮换——
    /// 菜单上写的是"下一张"，随机跳一张会让人莫名其妙。
    @objc private func nextWallpaperFromDock() {
        guard videos.count > 1 else { return }
        guard let next = Rotation.nextIndex(current: index, count: videos.count, mode: .sequential),
              next != index else { return }
        // 壁纸没开着也没关系：selectWallpaper 会顺手把它打开
        selectWallpaper(index: next, via: "dock")
    }

    func applicationWillTerminate(_ notification: Notification) {
        tickPlayTime()
        for p in players { p.pause() }
        if let t = activityToken { ProcessInfo.processInfo.endActivity(t) }
        Analytics.shared.finish()
    }

    // MARK: 播放

    private var currentVideo: URL? {
        guard index >= 0 && index < videos.count else { return nil }
        return videos[index]
    }

    private var currentName: String {
        if previewSource != nil { return "预览中" }
        return currentVideo?.deletingPathExtension().lastPathComponent ?? "（没有素材）"
    }

    // MARK: 秒播放（边下边播）

    /// 预览期间桌面上播的是远端直链；nil = 正常播库里那张
    private var previewSource: PreviewSource?
    /// 远端 item 已经准备好、正在等它的第一帧（还没接管桌面）
    private var previewPending = false
    /// 已经 readyToPlay 的预览 item：接管桌面时直接复用，省得再发一次请求
    private var preparedPreviewItem: AVPlayerItem?
    /// 预览前库里播的是第几张（预览没成时还原回它）
    private var previewBackupIndex: Int?
    /// 预览有没有真的接管过桌面。接过了，导入完成就得把正式壁纸还回去。
    private var previewOwnsDesktop = false
    /// 下载进度（浮层用）
    private var previewProgress: Double = 0
    /// 预览那条远端直链的总时长（秒）。用来把「预览播到哪」换算成比例，
    /// 好在换成正式壁纸时从同一个相对位置接着播。
    private var previewDuration: Double = 0
    /// 换成正式壁纸后要从预览的进度接着播（0~1 的比例）。
    /// 只用一次：rebuildBody 消费掉就作废，所以不会漏到别的重建上。
    private var pendingStartRatio: Double?
    /// 盯住预览 item 的状态：远端流拉不动时要收摊，不能留一块黑屏
    private var previewItemObservation: NSKeyValueObservation?
    /// 预热播放器：预览 item 的「临时代手」。
    ///
    /// 为什么必须有它：AVPlayerItem 只有挂在某个 AVPlayer 上才会真的发起加载。
    /// 光创建 item 然后观察它的 status，status 会永远停在 .unknown —— 流根本没开始拉。
    /// 所以先用这个播放器把流预热起来，等 readyToPlay 再摘下来交给正式播放器
    /// （热好的 item 交出去是瞬时的，不用重新拉，实测 0 秒）。
    private var previewWarmPlayer: AVPlayer?

    /// 桌面上这一秒真正在播的东西：预览期间是远端直链 + 请求头。
    private var displaySource: (url: URL, headers: [String: String])? {
        if let p = previewSource { return (p.url, p.headers) }
        guard let v = currentVideo else { return nil }
        return (v, [:])
    }

    /// 某个地址要带的请求头（只有预览那张远端地址有）
    private func headers(for url: URL) -> [String: String] {
        if let p = previewSource, p.url == url { return p.headers }
        return [:]
    }

    /// 远端直链拿到了：先把它准备好，等真的能播了再接管桌面
    private func beginPreview(_ src: PreviewSource) {
        let dbg = ProcessInfo.processInfo.environment["VW_PREVIEW_TEST"] != nil
        if dbg { print("[preview-dbg] beginPreview url=\(src.url.absoluteString.prefix(60)) isShowing=\(isShowing) pending=\(previewPending)") }
        guard !previewPending, previewSource == nil else { return }   // 已经在预览了
        guard isShowing else {
            if dbg { print("[preview-dbg] 放弃：isShowing=false（壁纸没接管桌面）") }
            return
        }                                                          // 壁纸没接管桌面，就不擅自接管
        previewPending = true

        let asset = AVURLAsset(url: src.url, options: ["AVURLAssetHTTPHeaderFieldsKey": src.headers])
        let item = AVPlayerItem(asset: asset)

        // 预热：把 item 挂到一个播放器上，流才会真的开始拉。
        // 只创建 item 不挂载，status 会永远停在 .unknown（实测 15 秒纹丝不动），
        // 后面「等 readyToPlay 才接管桌面」就变成了死等 —— 预览永远不会发生。
        let warm = AVPlayer()
        // 壁纸永远不该出声。`isMuted` 在某些系统版本上会被「重新获得音频会话」重置，
        // 所以再叠一层 volume=0（2026-12-10 用户反馈暂停后仍能听到声音）。
        warm.isMuted = true
        warm.volume = 0
        warm.automaticallyWaitsToMinimizeStalling = false
        warm.replaceCurrentItem(with: item)
        warm.play()
        previewWarmPlayer = warm

        previewItemObservation = item.observe(\.status, options: [.new]) { [weak self] obj, _ in
            if dbg { print("[preview-dbg] item.status=\(obj.status.rawValue) err=\(obj.error?.localizedDescription ?? "-")") }
            switch obj.status {
            case .readyToPlay:
                DispatchQueue.main.async { self?.takeOverDesktop(src, item: item) }
            case .failed:
                DispatchQueue.main.async { self?.abortPreview() }
            default:
                break
            }
        }
        // 兜底：远端流一直拉不动（CDN 慢 / 直链过期）就放弃预览。
        // 放弃 = 桌面保持原样，等下载处理完直接上正式壁纸 —— 总比留一块黑屏强。
        // 这条超时只是保险：正常情况下，预览还没就绪时下载就已经做完，
        // 那条路会把「等着的第一帧」直接取消掉（不会让远端流半路接管桌面）。
        DispatchQueue.main.asyncAfter(deadline: .now() + 90) { [weak self] in
            guard let self, self.previewPending else { return }
            self.abortPreview()
        }
    }

    /// 预览准备好了，正式接管桌面
    private func takeOverDesktop(_ src: PreviewSource, item: AVPlayerItem) {
        guard previewPending else { return }
        previewPending = false
        previewItemObservation?.invalidate()
        previewItemObservation = nil

        // 交棒：把 item 从预热播放器上摘下来，交给正式播放器。
        // 摘下来不会丢状态（实测仍是 readyToPlay），正式播放器拿到就能立刻开播，
        // 不用重新拉一遍流 —— 这是「秒播放」不卡顿的关键。
        // 卸载前先把声音彻底掐死：pause 不一定会让已经建立的音频管线立刻静音，
        // 置空 item 的瞬间还可能漏一声。volume=0 + isMuted 双保险。
        previewWarmPlayer?.volume = 0
        previewWarmPlayer?.isMuted = true
        previewWarmPlayer?.pause()
        previewWarmPlayer?.replaceCurrentItem(with: nil)
        previewWarmPlayer = nil

        previewBackupIndex = index
        previewSource = src
        preparedPreviewItem = item
        previewOwnsDesktop = true
        // item 已经 readyToPlay，这时读 duration 是本地值，不会卡主线程。
        // 记下来是为了等下载完换成正式壁纸时能从同一个相对位置接着播。
        let d = CMTimeGetSeconds(item.duration)
        previewDuration = d.isFinite && d > 0.5 ? d : 0
        rebuild()
        updateStatusItem()
    }

    /// 预览拉不起来：收摊，桌面回到原来的画面（还没接管就什么都不用做）
    private func abortPreview() {
        let had = previewSource != nil
        previewPending = false
        previewItemObservation?.invalidate()
        previewItemObservation = nil
        preparedPreviewItem = nil
        // 预热播放器还在拉流，放掉它别浪费带宽。
        previewWarmPlayer?.pause()
        previewWarmPlayer?.replaceCurrentItem(with: nil)
        previewWarmPlayer = nil
        guard had else { return }
        endPreview(finalVideo: nil)
    }

    /// 桌面上有没有任何「预览留下的东西」——四个标志 + 预热播放器 + 待交棒的 item，
    /// 少判一个就会漏掉一种「播放器还在后台放声」的情况。
    private var hasPreviewArtifact: Bool {
        previewOwnsDesktop || previewPending || previewSource != nil
            || previewWarmPlayer != nil || preparedPreviewItem != nil
    }

    /// 预览收摊。给了 finalVideo 就直接换成那张（秒播放的正常结局）。
    /// - Parameter restoreIndex: 结束时要不要把 index 退回预览前那张。
    ///   正式接管后由外部指定换成哪张时传 false，免得来回重建两次。
    private func endPreview(finalVideo: URL?, restoreIndex: Bool = true) {
        let hadPreview = previewSource != nil
        let wasPending = previewPending
        let backup = previewBackupIndex
        previewSource = nil
        previewBackupIndex = nil
        previewPending = false
        preparedPreviewItem = nil
        previewItemObservation?.invalidate()
        previewItemObservation = nil
        previewDuration = 0
        // 预热播放器是所有收摊路径的最终出口，这里统一放掉它。
        // 漏掉的后果：一个还在拉流的播放器挂在后台，白烧流量。
        previewWarmPlayer?.pause()
        previewWarmPlayer?.replaceCurrentItem(with: nil)
        previewWarmPlayer = nil
        // 预览的桌面归属在这里统一清掉。散在各个调用点手动置 false 早晚会漏一处
        // （漏了的后果：预览早就收摊了，导入完成却还把正式壁纸顶上去，抢用户的桌面）。
        previewOwnsDesktop = false
        // 注意：`hadPreview` 只看 previewSource，**不看 previewPending**。
        // 预览还在 pending（远端流已挂上预热播放器、但还没接管桌面）时，
        // hadPreview 是 false —— 早先这里直接 return，于是不 rebuild，
        // 桌面上那个旧播放器还挂着远端流继续播，用户点了暂停却看到画面照旧
        // （2026-12-10 用户实测到）。
        // 现在只要「曾经沾过预览」（pending 或已接管）就重建一次，把桌面切回正经壁纸。
        guard hadPreview || wasPending, restoreIndex else { return }
        if let finalVideo,
           let i = videos.firstIndex(where: { $0.lastPathComponent == finalVideo.lastPathComponent }) {
            index = i
        } else if let backup, backup < videos.count {
            index = backup
        }
        if isShowing { rebuild() }
        updateStatusItem()
    }

    /// 预览此刻播到哪（占全片的比例，0~1）。
    /// 换成正式壁纸时用它接着播：预览播的是远端原片，正式壁纸是处理过的成片
    /// （裁过片头片尾、还加了首尾淡化），两者时长不同，所以只能按比例换算，
    /// 照搬秒数会跳到不对的地方。
    private func capturePreviewRatio() -> Double? {
        guard previewSource != nil, previewDuration > 0.5 else { return nil }
        guard let p = players.first else { return nil }
        let now = CMTimeGetSeconds(p.currentTime())
        guard now.isFinite, now > 0.5 else { return nil }
        return min(max(now / previewDuration, 0), 0.97)
    }

    /// 等能播了再 seek 到指定位置。
    ///
    /// 注意不能观察传进来的 template item：`AVPlayerLooper` 会把它**复制**一份塞进
    /// 播放器，真正加载的是那份副本，模板自己的 status 永远停在 `.unknown`。
    /// 盯着模板等 readyToPlay 会永远等不到 —— 接续播放会静默失效，画面从 0 重来
    /// （这个坑实测过：收尾后播放头 36.9 → 71.9，就是从片头开始播的）。
    /// 所以要看 `player.currentItem`，那才是真正在播的那一个。
    private func seekWhenReady(player: AVPlayer, to time: CMTime, attempt: Int = 0) {
        if let current = player.currentItem, current.status == .readyToPlay {
            player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
            return
        }
        // 最多等 4 秒（40 × 0.1s）。等不到就算了 —— 从 0 开始播也比为了一个
        // seek 把画面卡住强。
        guard attempt < 40 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self, weak player] in
            guard let self, let player else { return }
            self.seekWhenReady(player: player, to: time, attempt: attempt + 1)
        }
    }

    /// 把刚处理好的正式壁纸换上桌面
    /// - Parameter startRatio: 从全片的哪个比例开始播（0~1）。
    ///   用来接上预览的进度 —— 画面不该倒回片头重来，用户看的是同一个视频。
    private func applyFinalWallpaper(_ url: URL, startRatio: Double? = nil) {
        if let i = videos.firstIndex(where: { $0.lastPathComponent == url.lastPathComponent }) {
            index = i
        }
        pendingStartRatio = startRatio
        if isShowing { rebuild() }
        updateStatusItem()
    }

    /// 远端流拉不动了（CDN 慢 / 直链过期）：收摊，桌面回到原来的画面
    private func previewFailed() {
        // 不能只判 previewSource：预览还在 pending（流已挂上预热播放器、未接管桌面）
        // 时它是 nil，早退就什么都不做，而那条流已经开始出声了
        // （2026-12-10 用户反馈：点暂停 → 显示加载失败 → 开始播音频）。
        guard previewSource != nil || previewPending || previewWarmPlayer != nil else { return }
        cancelPendingPreview()
        endPreview(finalVideo: nil)
    }

    /// 用户自己动了壁纸（换壁纸 / 关掉壁纸）：预览连同「正在等第一帧」一起作废
    private func cancelPendingPreview() {
        previewPending = false
        previewItemObservation?.invalidate()
        previewItemObservation = nil
        preparedPreviewItem = nil
        previewWarmPlayer?.pause()
        previewWarmPlayer?.replaceCurrentItem(with: nil)
        previewWarmPlayer = nil
    }

    @objc private func screenChanged() {
        if isShowing { rebuild() }
    }

    /// 视频原始显示尺寸（考虑旋转），读不到就返回 .zero
    private func naturalSize(of url: URL) -> CGSize {
        // 同步读 media 属性会在主线程卡几百毫秒（4K 素材尤其明显），主线程一卡，
        // 视频图层就跟着停住再补跳 —— 这正是「卡卡的」的手感。所以这里只查缓存。
        if let s = sizeCache[url] { return s }
        if !sizeLoading.contains(url) {
            sizeLoading.insert(url)
            // 请求头在主线程取好再交给后台线程：后台线程不该再去碰预览状态
            loadSize(of: url, headers: headers(for: url))
        }
        return .zero
    }

    /// 后台读尺寸写缓存；只有「竖屏判定会变」时才补一次 rebuild，避免来回重建
    private func loadSize(of url: URL, headers extra: [String: String]) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let asset: AVURLAsset
            if extra.isEmpty {
                asset = AVURLAsset(url: url)
            } else {
                // 远端直链：没请求头就读不到轨道（CDN 403），尺寸会一直是 0，
                // 竖屏素材就会被当成横屏铺满裁掉。
                asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": extra])
            }
            var size = CGSize.zero
            if let track = asset.tracks(withMediaType: .video).first {
                let s = track.naturalSize.applying(track.preferredTransform)
                size = CGSize(width: abs(s.width), height: abs(s.height))
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.sizeLoading.remove(url)
                self.sizeCache[url] = size
                let portrait = size.height > 0 && (size.width / size.height) < 0.98
                if portrait, self.displaySource?.url == url, self.isShowing {
                    self.rebuild()
                }
            }
        }
    }

    private func rebuild() {
        FrameHealth.shared.measure("rebuild") { rebuildBody() }
    }

    private func rebuildBody() {
        let wasPaused = isPaused
        // 接续播放：换正式壁纸时从预览的进度接着播。
        // 这个值只能用一次，用完就清 —— 不然下次无关的重建会被它带偏。
        let startRatio = pendingStartRatio
        pendingStartRatio = nil
        teardown()
        guard isShowing, let src = displaySource else { return }
        let url = src.url
        // 网页 / 流媒体壁纸：每屏一个 WKWebView，不走 AVPlayer 那套
        if url.scheme == WebStreams.scheme {
            rebuildWebBody(wasPaused: wasPaused)
            return
        }

        let desktopLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 1)
        let vsize = naturalSize(of: url)

        // 一份解码投给所有屏幕。以前每块屏各建一个 AVQueuePlayer，
        // 外接显示器时同一条素材会被解码两遍 —— 那是接屏最容易崩的地方。
        let player = AVQueuePlayer()
        player.isMuted = true
        player.volume = 0
        player.automaticallyWaitsToMinimizeStalling = false
        player.actionAtItemEnd = .advance

        // 模板 item。以前这里给 item 设过 preferredMaximumResolution 想把解码尺寸
        // 压到屏幕像素，实测在这条解码链路上不生效（交付尺寸仍是源尺寸），已撤掉。
        // 用户设了「只循环某一段」时用带 timeRange 的构造器；没设就走默认构造器，
        // 行为和老版本完全一致。
        let item: AVPlayerItem
        if let prepared = preparedPreviewItem, previewSource?.url == url {
            // 已经 readyToPlay 的那一个：直接复用，不再发一次请求（省一次 CDN 往返）
            item = prepared
            preparedPreviewItem = nil
            previewItemObservation = item.observe(\.status, options: [.new]) { [weak self] obj, _ in
                guard obj.status == .failed else { return }
                DispatchQueue.main.async { self?.previewFailed() }
            }
        } else if src.headers.isEmpty {
            item = AVPlayerItem(url: url)
        } else {
            // 远端直链（B 站 / YouTube 的 CDN）：必须带 Referer 和浏览器 UA，缺一个就 403。
            // 本地文件不加头 —— 凭空给 file:// 加请求头没有意义。
            let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": src.headers])
            item = AVPlayerItem(asset: asset)
            // 远端流可能拉不动（CDN 慢、直链过期）：item 失败就把预览收掉，
            // 桌面回到原来的画面，别留一块黑屏在那儿干等。
            previewItemObservation = item.observe(\.status, options: [.new]) { [weak self] obj, _ in
                guard obj.status == .failed else { return }
                DispatchQueue.main.async { self?.previewFailed() }
            }
        }
        let looper: AVPlayerLooper
        // 只有本地文件才按「循环某一段」处理：远端直链读时长会同步走网络，
        // 在主线程上干这件事会卡住整个界面。
        if url.isFileURL, Tuning.loopStart > 0 || Tuning.loopLength > 0,
           let range = Tuning.loopRange(total: duration(of: url)) {
            looper = AVPlayerLooper(player: player, templateItem: item, timeRange: range)
        } else {
            looper = AVPlayerLooper(player: player, templateItem: item)
        }
        loopers.append(looper)
        players.append(player)
        // 双保险：AVPlayerLooper 会不断替换 player 的 currentItem，
        // 静音是设在 player 上的、理论上会一直有效，但实测有过「桌面有声音」的反馈
        // （2026-12-10）。这里再挂一次 item 变化通知，每换一次就重申静音——
        // 壁纸永远不该出声，这点没有商量余地。
        player.isMuted = true
        itemObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemNewAccessLogEntry, object: player, queue: .main
        ) { [weak player] _ in
            player?.isMuted = true
        }

        var portraitPlan: RenderPlan?
        var firstPlan: RenderPlan?

        for screen in NSScreen.screens {
            // 外扩 24pt，抵消 WindowServer 对边缘的缩放，确保四边不留缝
            let frame = screen.frame.insetBy(dx: -24, dy: -24)
            let window = WallpaperWindow(
                contentRect: frame,
                styleMask: .borderless,
                backing: .buffered,
                defer: false
            )
            window.level = desktopLevel
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            window.ignoresMouseEvents = true
            window.isOpaque = true
            window.backgroundColor = .black
            window.hasShadow = false
            window.isReleasedWhenClosed = false
            window.acceptsMouseMovedEvents = false

            // 外壳铺满（含外扩），画面视图只占"屏幕那一眼"的大小 —— 不再随着外扩一起放大 2%~3%
            let host = NSView(frame: NSRect(origin: .zero, size: frame.size))
            host.wantsLayer = true
            host.layer?.backgroundColor = NSColor.black.cgColor
            window.contentView = host
            let view = WallpaperView(frame: host.bounds.insetBy(dx: 24, dy: 24))
            host.addSubview(view)

            // 横屏视频一律铺满：16:9 的片子放到 16:10 的屏幕上只差 11%，
            // 按「完整显示」会留下上下两条模糊补边，像画面被裁了一刀、中间又缩了一圈，很丑；
            // 而且系统桌面的静帧是按「铺满裁切」摆的，两边不一致时中间和背景还会错位。
            // 竖屏视频（手机壁纸）例外：铺满会裁掉一大半画面，仍按完整显示 + 模糊补边。
            let screenAR = screen.frame.width / max(screen.frame.height, 1)
            let videoAR = vsize.height > 0 ? vsize.width / vsize.height : screenAR
            let portrait = videoAR < 0.98 && screenAR > 1.2
            let plan = RenderPlan.make(screen: screen, videoSize: vsize,
                                       screenCount: NSScreen.screens.count)
            if portrait { portraitPlan = plan }
            if firstPlan == nil { firstPlan = plan }

            view.playerLayer.videoGravity = portrait ? .resizeAspect : .resizeAspectFill
            view.applyDim(plan.dimAlpha)
            view.applyTint(Tuning.brightness)
            view.setFilled(!portrait)

            window.setFrame(frame, display: true)
            window.orderFrontRegardless()
            window.setFrame(frame, display: true)

            view.playerLayer.player = player
            view.apply(videoSize: vsize)

            windows.append(window)
        }

        player.play()
        // play() 会把 rate 重置成 1，自定义倍速必须放在它后面；切壁纸 / 换屏幕重建时也走这里
        player.rate = Float(Tuning.speed)

        // 秒播放接续：从预览的进度接着播正式壁纸。
        // item 还没 readyToPlay 时 seek 是无效的（会被丢掉），所以等它 ready 再 seek。
        if let ratio = startRatio {
            let total = duration(of: url)
            if total > 0.5 {
                let target = CMTime(seconds: total * ratio, preferredTimescale: 600)
                seekWhenReady(player: player, to: target)
            }
        }

        // 挂上取证探针：记主线程卡顿和解码停顿，一分钟落一行日志
        if let p = firstPlan {
            FrameHealth.shared.bind(player: player, source: vsize, plan: p)
        }

        // 竖屏才需要补边：取一帧做一次模糊，之后播放期间零成本
        if let plan = portraitPlan {
            BackdropBlur.make(from: url, radius: plan.backdropRadius, headers: src.headers) { [weak self] img in
                guard let self, let img, self.currentVideo == url else { return }
                for w in self.windows {
                    (w.contentView?.subviews.first as? WallpaperView)?.applyBackdrop(img)
                }
            }
        }

        // 换壁纸时保持原来的暂停状态
        isPaused = wasPaused
        if isPaused { for p in players { p.pause() } }

        // 调试：打印每块屏幕、窗口、视图、图层、视频原始尺寸，核对缩放是否一致
        if ProcessInfo.processInfo.environment["VW_GEOM"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                for (i, w) in self.windows.enumerated() {
                    let host = w.contentView
                    let v = host?.subviews.first as? WallpaperView
                    let ps = self.players.first?.currentItem?.presentationSize ?? .zero
                    let vb = v?.bounds.size ?? .zero
                    let sc = v?.window?.backingScaleFactor ?? 0
                    let fillScale = (vb.width > 0 && ps.width > 0)
                        ? max(vb.width / ps.width, vb.height / ps.height) : 0
                    print("[geom] screen=\(NSScreen.screens[i].frame.size) backing=\(sc)")
                    print("[geom] window=\(w.frame.size) view=\(vb) origin=\(v?.frame.origin ?? .zero)")
                    print(String(format: "[geom] video=%@ aspectFillScale=%.4f %@ gravity=%@",
                                 "\(Int(ps.width))x\(Int(ps.height))", fillScale,
                                 v?.debugInfo ?? "",
                                 String(describing: v?.playerLayer.videoGravity ?? .resizeAspectFill)))
                }
                exit(0)
            }
        }
    }

    private func teardown() {
        FrameHealth.shared.unbind()
        if let o = itemObserver {
            NotificationCenter.default.removeObserver(o)
            itemObserver = nil
        }
        for l in loopers { l.disableLooping() }
        for p in players {
            // 先掐声音再停：pause 之后音频管线不是立刻断的，
            // 置空 items 那一刻可能漏一声（用户听到过「暂停了还有声音」）。
            p.volume = 0
            p.isMuted = true
            p.pause()
            p.removeAllItems()
        }
        for w in webViews { w.shutdown() }
        for w in windows { w.orderOut(nil); w.contentView = nil }
        loopers.removeAll()
        players.removeAll()
        webViews.removeAll()
        windows.removeAll()
    }

    // MARK: 网页 / 流媒体壁纸

    /// 网页壁纸的每屏 WKWebView（浏览器渲染没法像视频那样单解码投多屏，天然每屏一个实例）
    private var webViews: [WebWallpaperView] = []

    /// 网页 / 流媒体壁纸的 rebuild：结构跟视频版一致（每屏一个桌面窗口），
    /// 只是内容视图换成 WKWebView —— 不下载不转码，URL 直接渲染。
    private func rebuildWebBody(wasPaused: Bool) {
        guard isShowing, let url = currentVideo else { return }
        let desktopLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 1)
        let target = WebStreams.targetURL(for: url)
        let isPlayer = WebEmbed.isPlayerPage(target.absoluteString)

        for screen in NSScreen.screens {
            let frame = screen.frame.insetBy(dx: -24, dy: -24)
            let window = WallpaperWindow(
                contentRect: frame,
                styleMask: .borderless,
                backing: .buffered,
                defer: false
            )
            window.level = desktopLevel
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            window.ignoresMouseEvents = true
            window.isOpaque = true
            window.backgroundColor = .black
            window.hasShadow = false
            window.isReleasedWhenClosed = false
            window.acceptsMouseMovedEvents = false

            let host = NSView(frame: NSRect(origin: .zero, size: frame.size))
            host.wantsLayer = true
            host.layer?.backgroundColor = NSColor.black.cgColor
            window.contentView = host
            let wv = WebWallpaperView(frame: host.bounds.insetBy(dx: 24, dy: 24),
                                      urlString: target.absoluteString,
                                      isPlayerPage: isPlayer,
                                      capFPS: Tuning.webFrameCap)
            host.addSubview(wv)
            webViews.append(wv)

            window.setFrame(frame, display: true)
            window.orderFrontRegardless()
            window.setFrame(frame, display: true)

            windows.append(window)
        }

        // 换壁纸时保持原来的暂停状态（自动暂停期间切到网页壁纸同样要停在暂停态）
        isPaused = wasPaused
        if isPaused { for w in webViews { w.pauseMedia() } }
    }

    // MARK: 画面微调

    /// 只在设了循环片段时才同步读一次时长；读到的值缓存住，不反复碰磁盘
    private func duration(of url: URL) -> Double {
        if let d = durationCache[url] { return d }
        let seconds = CMTimeGetSeconds(AVURLAsset(url: url).duration)
        let v = seconds.isFinite && seconds > 0 ? seconds : 0
        durationCache[url] = v
        return v
    }

    /// 设置变了：实时项尽量只改现有对象，别为了拖一下滑杆就把桌面窗口全重建一遍
    @objc private func tuningChanged(_ note: Notification) {
        let key = note.userInfo?["key"] as? String ?? ""
        switch key {
        case Tuning.Key.speed:
            guard !isPaused else { return }
            for p in players { p.rate = Float(Tuning.speed) }
        case Tuning.Key.brightness:
            for w in windows {
                (w.contentView?.subviews.first as? WallpaperView)?.applyTint(Tuning.brightness)
            }
        case Tuning.Key.loopStart, Tuning.Key.loopLength, "reset":
            // AVPlayerLooper 的 timeRange 只能在构造时给，改区间只能换循环器。
            // 不能走 rebuild()：整栈重建会把窗口 orderOut 再新建，新窗口要等解码出
            // 第一帧才有画面，中间那几百毫秒露的是窗口黑底 —— 用户拖一下滑杆就黑闪一下。
            if isShowing { relaunchLoopers() }
        default:
            break   // 生成层：下次导入 / 重新生成时才生效，不惊动正在播的画面
        }
    }

    /// 换循环区间：窗口、playerLayer 原地不动，只把每个 player 上的循环器换掉。
    /// 画面连续不断流，代价只是循环从头开始 —— 拖滑杆本来就是重设区间的语义。
    private func relaunchLoopers() {
        // 预览播的是远端直链，换循环区间会把它换回本地那张；预览期间不插手
        guard previewSource == nil else { return }
        guard let url = currentVideo else { return }
        let range = Tuning.loopStart > 0 || Tuning.loopLength > 0
            ? Tuning.loopRange(total: duration(of: url)) : nil
        for l in loopers { l.disableLooping() }
        loopers.removeAll()
        for p in players {
            p.pause()
            p.removeAllItems()
            let item = AVPlayerItem(url: url)
            let looper: AVPlayerLooper
            if let range {
                looper = AVPlayerLooper(player: p, templateItem: item, timeRange: range)
            } else {
                looper = AVPlayerLooper(player: p, templateItem: item)
            }
            loopers.append(looper)
            p.play()
            p.rate = Float(Tuning.speed)
        }
        // 换循环区间不改变暂停状态：原来暂停着的继续暂停
        if isPaused { for p in players { p.pause() } }
    }

    /// 「用新设置重新生成这张壁纸」：按新帧率 / 淡化 / 片段长度再生成一份。
    /// 写成新文件、绝不覆盖或删掉用户原来那张，生成完自动切过去。
    @objc private func regenerateWithTuning() {
        guard let cur = currentVideo, let ffmpeg = Transcoder.ffmpegURL else {
            libraryWC?.setBusy(false, progress: 0, text: "找不到视频处理组件（ffmpeg）")
            return
        }
        libraryWC?.setBusy(true, progress: 0, text: "正在按新设置重新生成…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                guard let info = Transcoder.probe(cur) else {
                    throw NSError(domain: "Tuning", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "读不到当前视频信息"])
                }
                let size = Transcoder.targetSize(for: info)
                let end = Tuning.maxDuration > 0 ? min(info.duration, Tuning.maxDuration) : info.duration
                let base = cur.deletingPathExtension().lastPathComponent
                let dir = Source.libraryDir
                var dest = dir.appendingPathComponent(base + "-微调.mp4")
                var n = 2
                while FileManager.default.fileExists(atPath: dest.path) {
                    dest = dir.appendingPathComponent(base + "-微调 \(n).mp4")
                    n += 1
                }
                let tc = Transcoder(ffmpeg: ffmpeg)
                try tc.transcode(input: cur, output: dest, info: info, size: size,
                                 start: 0, end: end, watermark: nil)
                _ = Thumbs.image(for: dest)
                let name = dest.lastPathComponent
                DispatchQueue.main.async {
                    self.videos = Source.load()
                    if let i = self.videos.firstIndex(where: { $0.lastPathComponent == name }) {
                        self.index = i
                    }
                    self.libraryWC?.setBusy(false, progress: 1, text: "已按新设置生成")
                    if self.isShowing {
                        self.rebuild()
                        self.pushLockScreen()
                    }
                    self.libraryWC?.reload()
                }
            } catch {
                let msg = error.localizedDescription
                DispatchQueue.main.async {
                    self.libraryWC?.setBusy(false, progress: 0, text: "重新生成失败：\(msg)")
                }
            }
        }
    }

    // MARK: 菜单栏

    private func buildStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        if let button = item.button {
            button.target = self
            button.action = #selector(statusClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])

            // 悬停自动展开：透明子视图只负责报 mouseEntered/Exited，
            // hitTest 返回 nil 让点击照常落到按钮上（不改变原来的点击语义）
            let catcher = HoverCatcher()
            catcher.frame = button.bounds
            catcher.autoresizingMask = [.width, .height]
            catcher.onEnter = { [weak self] in self?.scheduleHoverOpen() }
            catcher.onExit = { [weak self] in self?.cancelHoverOpen() }
            button.addSubview(catcher)
            hoverCatcher = catcher

            // 兜底：按钮自己也挂一份 tracking。两份都触发时 scheduleHoverOpen 会
            // 取消重排（幂等），只是多等 0.22s，不影响功能。
            let probe = StatusHoverProbe()
            probe.onEnter = { [weak self] in self?.scheduleHoverOpen() }
            probe.onExit = { [weak self] in self?.cancelHoverOpen() }
            let area = NSTrackingArea(rect: .zero,
                                      options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: probe, userInfo: nil)
            button.addTrackingArea(area)
            hoverProbe = probe

            // 调试：把图标在屏幕上的位置打出来，方便外部脚本把鼠标移过去验证悬停
            if hoverDebug {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                    guard let self, let f = self.buttonScreenFrame() else { return }
                    self.hoverLog("button screen=\(NSStringFromRect(f)) mouse=\(NSEvent.mouseLocation)")
                }
            }
        }
        updateStatusItem()
    }

    /// 鼠标停住一小会儿再弹：从图标上一划而过（去点别的菜单栏项）不该弹窗
    private func scheduleHoverOpen() {
        cancelHoverOpen()
        // 双击刚打开过壁纸库：静默期内不再自动弹面板
        guard Date() >= hoverSuppressUntil else {
            hoverLog("双击静默期 → 不弹")
            return
        }
        guard menuPanel?.isShown != true else { return }
        hoverLog("enter → 排 0.22s")
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // 到点再确认一次鼠标真的还在图标上（直接算按钮的屏幕矩形，不依赖事件状态）
            guard self.buttonScreenFrame()?.contains(NSEvent.mouseLocation) == true,
                  let b = self.statusItem?.button else {
                self.hoverLog("到点但鼠标已离开")
                return
            }
            self.openPanelByHover(b)
        }
        hoverOpenWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: work)
    }

    private func cancelHoverOpen() {
        if hoverOpenWork != nil { hoverLog("exit → 取消") }
        hoverOpenWork?.cancel()
        hoverOpenWork = nil
    }

    private let hoverDebug = ProcessInfo.processInfo.environment["VW_HOVER_DEBUG"] != nil
    private func hoverLog(_ s: String) {
        guard hoverDebug else { return }
        print("[hover] \(s)")
        fflush(stdout)
    }

    /// 悬停打开：跟点击打开一样的面板，但不抢键盘焦点（用户可能正在别处打字）
    private func openPanelByHover(_ button: NSStatusBarButton) {
        guard let panel = ensurePanel() else { return }
        guard !panel.isShown else { return }
        // 刚收起来的那一下别再立刻弹回
        if Date().timeIntervalSince(panel.lastDismiss) < 0.25 { return }
        panel.show(relativeTo: button, data: makePanelData(), focus: false)
        hoverOpenedAt = Date()
        hoverLog("panel 已显示 frame=\(NSStringFromRect(panel.window?.frame ?? .zero))")
        Analytics.shared.track("panel_open_hover")
        Updater.shared.nudge()
        startHoverCloseWatcher()
    }

    /// 面板展开期间盯着鼠标：离开图标和面板超过 0.35s 就收起来。
    /// 用轮询而不是全局 mouseMoved —— 全局监听需要额外权限，这里 0.12s 一次开销可忽略。
    private func startHoverCloseWatcher() {
        guard hoverCloseTimer == nil else { return }
        hoverLeaveSince = nil
        let t = Timer(timeInterval: 0.12, repeats: true) { [weak self] _ in
            self?.checkHoverLeave()
        }
        RunLoop.main.add(t, forMode: .common)
        hoverCloseTimer = t
    }

    private func stopHoverCloseWatcher() {
        hoverCloseTimer?.invalidate()
        hoverCloseTimer = nil
        hoverLeaveSince = nil
    }

    private func checkHoverLeave() {
        guard let panel = menuPanel, panel.isShown else {
            stopHoverCloseWatcher()
            return
        }
        let p = NSEvent.mouseLocation
        let inButton = buttonScreenFrame()?.contains(p) == true
        let inPanel = panel.window?.frame.contains(p) ?? false
        if inButton || inPanel {
            hoverLeaveSince = nil
            return
        }
        if hoverLeaveSince == nil { hoverLeaveSince = Date() }
        if let since = hoverLeaveSince, Date().timeIntervalSince(since) > 0.35 {
            hoverLog("离开 0.35s → 自动收起")
            panel.dismiss()
            stopHoverCloseWatcher()
        }
    }

    private func buttonScreenFrame() -> NSRect? {
        guard let b = statusItem?.button, let w = b.window else { return nil }
        return w.convertToScreen(b.convert(b.bounds, to: nil))
    }

    private func statusImage() -> NSImage? {
        // 菜单栏用彩色果冻（和 Dock、网站同一个 logo）；资源缺失才退回系统符号
        if let mark = BrandMark.menu { return mark }
        return NSImage(
            systemSymbolName: isShowing ? "photo.on.rectangle.fill" : "photo.on.rectangle",
            accessibilityDescription: "Dòng"
        )
    }

    private func updateStatusItem() {
        guard let item = statusItem else { return }
        if let button = item.button {
            // 自动暂停时：图标变暗 + 果冻停摆 + 提示写明原因。
            // 只停播放、窗口还在，所以面板照常能点、壁纸照常能换。
            let autoPaused = autoPauseReason != nil
            button.alphaValue = (isShowing || isFirstRun) ? 1.0 : 0.4
            var tip = isShowing
                ? "Dòng：\(currentName)"
                : (isFirstRun ? "Dòng：点一下挑一张动态壁纸"
                              : "Dòng 已关闭（点此可重新开启）")
            if let reason = autoPauseReason {
                tip += "\n已因\(reason.label)自动暂停（条件解除后自动续播）"
            }
            button.toolTip = tip
            if !updateHint.isEmpty {
                button.toolTip = (button.toolTip ?? "") + "\n" + updateHint
            }
            // 有新版本：图标右边点一颗小圆点（非阻断提示，用户可忽略）
            if Updater.shared.noticeRelease != nil {
                button.attributedTitle = NSAttributedString(
                    string: " ●",
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 7, weight: .bold),
                        .foregroundColor: NSColor.systemOrange,
                        .baselineOffset: 5,
                    ])
            } else if !button.title.isEmpty {
                button.title = ""
            }
            // 果冻会左右晃：平时慢晃，后台生成壁纸时晃得更起劲，关掉壁纸就停下。
            // 自动暂停时用 .off 让果冻停在静态帧（用户定的样式：停摆、不换图标）。
            MenuBarSway.shared.update(on: button, image: statusImage(),
                                      mood: autoPaused ? .off : swayMood)
        }
        // 面板开着的时候顺手刷新数字
        if menuPanel?.isShown == true, let button = item.button {
            menuPanel?.refresh(makePanelData())
            _ = button
        }
    }

    /// 菜单栏果冻这会儿该多活泼：干活时晃得凶一点
    private var swayMood: MenuBarSway.Mood {
        if isDownloading || isImporting { return .busy }
        // 还没挑过壁纸的时候也让它在动：告诉人「我在这儿，等我被点」
        return (isShowing || isFirstRun) ? .calm : .off
    }

    /// 菜单里显示的名字：去掉扩展名
    private func displayName(for url: URL) -> String {
        WebStreams.displayName(for: url) ?? url.deletingPathExtension().lastPathComponent
    }

    // MARK: 自绘面板

    @objc private func statusClicked(_ sender: NSStatusBarButton) {
        // 右键只弹自己的菜单：先把悬停面板立刻收掉，否则菜单和面板会叠在一起
        if NSApp.currentEvent?.type == .rightMouseUp {
            prepareForContextMenu()
            showSystemMenu()
            return
        }
        // 双击判定：clickCount 为主，但状态栏按钮上它不一定准（实测可能两下都给 1），
        // 所以「两次点击间隔 < 0.45s」也当成双击 —— 这是用户真正会做的动作。
        let now = Date()
        let gap = now.timeIntervalSince(lastStatusClickAt)
        lastStatusClickAt = now
        if (NSApp.currentEvent?.clickCount ?? 1) >= 2 || gap < 0.45 {
            openLibraryByDoubleClick()
            return
        }
        // 悬停刚自动弹出来的这一下点击，别顺手就把它收掉 ——
        // 用户多半只是手停在图标上习惯性点了一下，期待的是"继续看着面板"
        if menuPanel?.isShown == true, Date().timeIntervalSince(hoverOpenedAt) < 0.7 {
            return
        }
        togglePanel(sender)
    }

    /// 双击菜单栏图标：先无条件把悬停弹出的面板关掉，再打开壁纸库。
    /// 用户的诉求很简单 —— 双击时不管面板是不是悬停弹出来的，都必须收掉。
    private func openLibraryByDoubleClick() {
        // doubleAction 和 clickCount 两条通路都可能走到这里，做个幂等，别重复开库
        guard Date().timeIntervalSince(lastDoubleHandled) > 0.4 else { return }
        lastDoubleHandled = Date()
        hoverLog("双击 → 强关面板 + 开壁纸库")

        closePanelHard()
        showLibrary()
        // showLibrary 会重扫库 + 刷新窗口，可能占住主线程几百毫秒；
        // 静默期从它返回之后开始算，否则这段时间被吃掉、面板还会再弹一次
        hoverSuppressUntil = Date().addingTimeInterval(1.2)
        Analytics.shared.track("library_open", ["via": "double_click"])
    }

    /// 强制收起悬停面板：立刻关一次，再在两个时间点兜底检查，
    /// 防止「面板正在播动画 / 悬停逻辑刚好又弹了一次」导致关不掉。
    /// 弹右键菜单之前：把悬停面板立刻收掉并进入静默期，
    /// 保证屏幕上只剩右键菜单，不会和面板叠在一起。
    private func prepareForContextMenu() {
        hoverLog("右键 → 先收起悬停面板")
        cancelHoverOpen()
        stopHoverCloseWatcher()
        hoverSuppressUntil = Date().addingTimeInterval(1.5)
        menuPanel?.dismissImmediately()
    }

    private func closePanelHard() {
        cancelHoverOpen()
        stopHoverCloseWatcher()
        hoverSuppressUntil = Date().addingTimeInterval(1.5)
        // 立刻收，不播退场动画：壁纸库窗口马上要盖上来
        menuPanel?.dismissImmediately()

        for delay in [0.12, 0.35] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.cancelHoverOpen()
                if self.menuPanel?.isShown == true {
                    self.hoverLog("兜底再关一次面板")
                    self.menuPanel?.dismissImmediately()
                    self.stopHoverCloseWatcher()
                }
                self.hoverSuppressUntil = Date().addingTimeInterval(0.9)
            }
        }
    }

    /// 面板只建一次；悬停和点击走同一条路
    @discardableResult
    private func ensurePanel() -> MenuPanelController? {
        if let existing = menuPanel { return existing }
        let panel = MenuPanelController()
        let body = panel.body
        body.onSelect = { [weak self] i in self?.selectWallpaper(index: i) }
        body.onOpenLibrary = { [weak self] in
            self?.menuPanel?.dismiss()
            self?.showLibrary()
        }
        // 面板里粘链接：下载 → 优化 → 入库 → 换壁纸，全程在后台做完。
        // 不要再去 showLibrary() 了 —— 这块小面板存在的意义就是不用把壁纸库翻出来。
        body.onPasteLink = { [weak self] link in
            guard let self else { return }
            self.importLink(link, background: true)
        }
        menuPanel = panel
        return panel
    }

    private func togglePanel(_ button: NSStatusBarButton) {
        guard let panel = ensurePanel() else { return }
        if panel.isShown {
            panel.dismiss()
            stopHoverCloseWatcher()
            return
        }
        // 刚被面板外的这一下点掉的，不要再弹回来
        if Date().timeIntervalSince(panel.lastDismiss) < 0.25 { return }
        panel.show(relativeTo: button, data: makePanelData())
        Analytics.shared.track("panel_open")
        // 用户主动打开面板是个自然的时机，顺手确认一下有没有新版本
        Updater.shared.nudge()
    }

    private func makePanelData() -> PanelData {
        FrameHealth.shared.measure("panelData") { buildPanelData() }
    }

    private func buildPanelData() -> PanelData {
        var d = PanelData()
        d.isEnabled = isShowing
        d.wallpapers = videos.map { displayName(for: $0) }
        d.currentIndex = index

        d.thumbs = videos.map { GalleryThumb.cached(for: $0) }

        if videos.indices.contains(index) {
            let video = videos[index]
            let info = GalleryThumb.info(for: video)
            d.name = displayName(for: video)
            d.meta = info.descriptor
            d.duration = info.duration
            d.thumb = GalleryThumb.cached(for: video)
        }
        d.diskText = libraryDiskText()
        d.todayText = PlayTime.todayText()
        return d
    }

    /// 壁纸目录 + 封面缓存的实际占用
    private func libraryDiskText() -> String {
        let fm = FileManager.default
        var total = 0
        for dir in [Source.libraryDir, GalleryThumb.dir] {
            let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
            for f in files {
                total += (try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            }
        }
        let mb = Double(total) / 1_048_576
        if mb >= 1024 { return String(format: "%.1f GB", mb / 1024) }
        return String(format: "%.0f MB", mb)
    }

    /// 每 20 秒记一次「今天播了多久」，关掉或暂停就不记
    private func startPlayTimer() {
        lastTick = Date()
        playTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            self?.tickPlayTime()
        }
    }

    // MARK: 壁纸目录监听

    private func startLibraryWatcher() {
        let dir = Source.libraryDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fd = open(dir.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .delete, .rename], queue: .main)
        src.setEventHandler { [weak self] in self?.scheduleRescan() }
        src.setCancelHandler { close(fd) }
        src.resume()
        libWatcher = src
    }

    /// 拷贝大文件会连续触发事件，等目录安静 1.5 秒再扫，免得读进写了一半的文件
    private func scheduleRescan() {
        libRescanWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.rescanLibrary() }
        libRescanWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    /// 重新扫一遍目录。只在文件列表真的变了时刷新，避免打断正在播的画面
    private func rescanLibrary() {
        let keep = currentVideo?.lastPathComponent
        let fresh = FrameHealth.shared.measure("libScan") { Source.load() }
        let oldNames = videos.map { $0.lastPathComponent }
        let newNames = fresh.map { $0.lastPathComponent }
        guard newNames != oldNames else { return }
        videos = fresh
        if let keep, let i = videos.firstIndex(where: { $0.lastPathComponent == keep }) {
            index = i
        } else if index >= videos.count {
            index = 0
        }
        updateStatusItem()
        libraryWC?.reload()
    }

    private func tickPlayTime() {
        let now = Date()
        let delta = now.timeIntervalSince(lastTick)
        lastTick = now
        guard isShowing, !isPaused, !windows.isEmpty, delta > 0 else { return }
        FrameHealth.shared.measure("playTime") { PlayTime.add(min(delta, 60)) }
    }

    private func selectWallpaper(index i: Int, via: String = "menu") {
        guard i >= 0, i < videos.count else { return }
        // 预览期间用户自己换了壁纸：**只收预览，不动后台**。
        // 用户的诉求（2026-12-09）：「预览的时候可以随意切换在桌面显示的壁纸，
        // 但是后台必须要继续去下载」。所以这里只清预览播放器与桌面归属，
        // 下载器 / 转码器一律不碰，下载进度、.part 都保留；下载完成后按老规矩入库，
        // 不替用户把桌面换掉（他已经在看别的那张了）。
        // 收预览时显式要求 rebuild：endPreview 内部只有在「曾经沾过预览」时才重建，
        // 这里再兜一层，确保桌面一定回到正经壁纸（不是挂在远端流上）。
        if previewSource != nil || previewPending {
            cancelPendingPreview()
            endPreview(finalVideo: nil)
            // pending 阶段收摊时 endPreview 可能没重建（历史行为），这里补一次，
            // 免得「删掉预览后切壁纸切不走」。
            if isShowing { rebuild() }
        }
        let switched = i != index
        // 切完不收起面板：频繁对比不同壁纸时，不用每次都回去点一遍图标
        if i == index {
            if !isShowing { setEnabled(true, via: via) }
        } else {
            index = i
            if !isShowing {
                setEnabled(true, via: via)
            } else {
                rebuild()
                updateStatusItem()
                pushLockScreen()
                libraryWC?.reload()
            }
        }
        // 内容变了（封面 / "正在使用" / 底下那排缩略图）就地刷新，面板位置不动
        if menuPanel?.isShown == true {
            menuPanel?.refresh(makePanelData())
        }
        // 埋点：切到哪一张不重要，重要的是从哪儿切的、库里一共几张
        if switched {
            Analytics.shared.track("wallpaper_switch", ["via": via, "lib_n": videos.count])
        }
    }

    // MARK: 自动轮换

    /// 按当前规则换到下一张。source 只用于埋点（launch / timer / unlock / wake）。
    ///
    /// 只在壁纸已经接管桌面时切：用户把壁纸关了，轮换不该擅自把桌面换掉。
    /// 库里只有一张时直接跳过，免得白重建一次播放器。
    private func rotateWallpaper(source: String) {
        // 预览期间不轮换：桌面正播着刚贴进来的那条，换走了用户会以为没生效
        guard previewSource == nil else { return }
        guard isShowing, videos.count > 1 else { return }
        // 「换哪张」交给纯函数，跟自测跑的是同一份逻辑
        guard let next = Rotation.nextIndex(current: index, count: videos.count),
              next != index else { return }
        selectWallpaper(index: next, via: "auto_\(source)")
    }

    /// 调试用：验证轮换的偏好读写与「下一张」算法，不碰桌面
    private func runRotationSelfTest() {
        func p(_ s: String) { print("[rotate-test] \(s)") }
        p("defaults enabled=\(Rotation.enabled) mode=\(Rotation.mode.rawValue) "
          + "launch=\(Rotation.onLaunch) interval=\(Rotation.interval) "
          + "unlock=\(Rotation.onUnlock) wake=\(Rotation.onWake)")

        // 写入 → 读回
        Rotation.enabled = true
        Rotation.mode = .sequential
        Rotation.onLaunch = false
        Rotation.onUnlock = true
        Rotation.onWake = true
        Rotation.interval = 3600
        p("afterWrite enabled=\(Rotation.enabled) mode=\(Rotation.mode.rawValue) "
          + "launch=\(Rotation.onLaunch) interval=\(Rotation.interval) "
          + "unlock=\(Rotation.onUnlock) wake=\(Rotation.onWake)")

        // 顺序：0→1→2→3→0
        var seqWalk: [Int] = [0]
        var cur = 0
        for _ in 0..<4 {
            guard let n = Rotation.nextIndex(current: cur, count: 4, mode: .sequential) else { break }
            seqWalk.append(n); cur = n
        }
        p("sequential(4)=\(seqWalk)")

        // 随机：每次都必须 ≠ 当前，且多跑几次应覆盖到多个下标
        var cur2 = 0
        var hits = Set<Int>()
        var allChanged = true
        for _ in 0..<30 {
            guard let n = Rotation.nextIndex(current: cur2, count: 4, mode: .random) else { allChanged = false; break }
            if n == cur2 { allChanged = false }
            hits.insert(n); cur2 = n
        }
        p("random(4) allChanged=\(allChanged) covered=\(hits.sorted())")

        // 单张 / 越界：都没得换
        p("edge count1=\(String(describing: Rotation.nextIndex(current: 0, count: 1, mode: .random))) "
          + "count0=\(String(describing: Rotation.nextIndex(current: 0, count: 0))) "
          + "oob=\(String(describing: Rotation.nextIndex(current: 5, count: 4)))")

        // 还原默认，别把测试值留下
        Rotation.enabled = false
        Rotation.mode = .random
        Rotation.onLaunch = true
        Rotation.onUnlock = false
        Rotation.onWake = false
        Rotation.interval = 0
        exit(0)
    }

    // MARK: 系统菜单（右键兜底）

    fileprivate func showSystemMenu() {
        let menu = buildMenu()
        menu.delegate = self
        statusItem?.menu = menu
        statusItem?.button?.performClick(nil)
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        // 有新版本就把它放第一条：非阻断的提示，不打扰但看得见
        if let r = Updater.shared.noticeRelease {
            let item = NSMenuItem(title: "新版本 \(r.displayName) 可用（也可在头像主页点更新）…",
                                  action: #selector(menuUpdateNow), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
            menu.addItem(.separator())
        }
        let check = NSMenuItem(title: "检查更新…", action: #selector(menuCheckUpdate),
                               keyEquivalent: "")
        check.target = self
        menu.addItem(check)
        menu.addItem(.separator())
        // 反馈「卡」的时候，让人一键把数字拿走，不用教任何人去翻日志
        let diag = NSMenuItem(title: "复制诊断信息（反馈卡顿时用）",
                              action: #selector(menuCopyDiag), keyEquivalent: "")
        diag.target = self
        menu.addItem(diag)
        menu.addItem(.separator())
        // 右键只留一个出口：切壁纸、壁纸库都在左键面板里了
        let quit = NSMenuItem(title: "退出 Dòng", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        return menu
    }

    @objc private func menuCheckUpdate() {
        Updater.shared.check(manual: true)
    }

    /// 把这一段时间的帧健康数字放到剪贴板：主线程卡顿次数/最久、解码停顿次数、现场参数
    @objc private func menuCopyDiag() {
        FrameHealth.shared.copySummary()
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "诊断信息已复制"
        a.informativeText = "把剪贴板里的内容发给我们即可。\n"
            + "里面只有数字：屏幕与素材尺寸、卡顿次数与时长，不含任何壁纸文件名或路径。"
        a.addButton(withTitle: "好")
        a.addButton(withTitle: "显示日志")
        if a.runModal() == .alertSecondButtonReturn {
            FrameHealth.shared.revealLog()
        }
    }

    @objc private func menuUpdateNow() {
        guard let r = Updater.shared.noticeRelease else { return }
        Updater.shared.download(r)
    }

    // MARK: 动作

    // MARK: 管理窗口

    @objc func showLibrary() {
        // 谁把它叫出来的，日志里留一笔：粘链接生成壁纸不该出现在这里
        print("[library] showLibrary")
        if libraryWC == nil {
            libraryWC = FrameHealth.shared.measure("libBuild") {
                LibraryWindowController(delegate: self)
            }
        }
        // 每次开窗都按磁盘实际内容重扫，别拿启动时的旧清单给人看
        FrameHealth.shared.measure("libRescan") { rescanLibrary() }
        FrameHealth.shared.measure("libReload") { libraryWC?.reload() }
        NSApp.activate(ignoringOtherApps: true)
        libraryWC?.showWindow(nil)
        // Dòng 是 accessory 菜单栏应用：单靠 activate + makeKeyAndOrderFront，
        // 打开瞬间容易被别的 App 盖住，看起来像"没打开"。
        // 所以打开那一下先抬到浮动层确保能看见；但只维持很短时间就降回普通层级——
        // 之前一直是 .floating，导致壁纸库永远压在所有窗口/弹窗上面（用户反馈体验差）。
        if let w = libraryWC?.window {
            // 打开时抬到浮动层，确保用户能看见（Dòng 是菜单栏应用，普通层级容易被盖住）。
            // 只在「用户真的切走」时降回普通层级，绝不按时间自动降级 ——
            // 用户可能正在里面挑壁纸，停多久都该一直浮在前面，不能被定时器打断。
            w.level = .floating
            w.makeKeyAndOrderFront(nil)
            libraryLevelObservers.forEach { NotificationCenter.default.removeObserver($0) }
            libraryWorkspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
            // 主判据：别的 App 被激活 = 用户切走了。
            // 这个信号不依赖 Dòng 自己是不是 active（菜单栏 app 常常不抢焦点），最可靠。
            libraryWorkspaceObservers = [
                NSWorkspace.shared.notificationCenter.addObserver(
                    forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
                ) { [weak w, weak self] note in
                    guard let w, w.level == .floating else { return }
                    let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                    guard app?.bundleIdentifier != Bundle.main.bundleIdentifier else { return }
                    self?.levelLog("别的 App 被激活 → 降级")
                    w.level = .normal
                },
            ]
            // 补充：Dòng 自己失活时也降级（有些路径不会激活别的 App）
            libraryLevelObservers = [
                NotificationCenter.default.addObserver(
                    forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
                ) { [weak w, weak self] _ in
                    self?.levelLog("App 失活 → 降级")
                    guard let w, w.level == .floating else { return }
                    w.level = .normal
                },
            ]
        } else {
            libraryWC?.window?.makeKeyAndOrderFront(nil)
        }
        // 打开壁纸库也算「用户打开」，顺手确认一下有没有新版本（1 分钟内不重复）
        Updater.shared.nudge()
    }

    /// 开机自启开关（设置窗口调用）
    private func setAutostart(_ on: Bool) {
        let fm = FileManager.default
        if on {
            try? fm.createDirectory(at: launchAgentURL.deletingLastPathComponent(),
                                    withIntermediateDirectories: true)
            let exe = Bundle.main.executablePath ?? ""
            let plist: [String: Any] = [
                "Label": "com.zhanghangshuo.videowallpaper",
                "ProgramArguments": [exe],
                "RunAtLoad": true,
                "KeepAlive": false,
                "ProcessType": "Interactive",
            ]
            if let d = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                try? d.write(to: launchAgentURL)
            }
        } else {
            try? fm.removeItem(at: launchAgentURL)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            p.arguments = ["bootout", "gui/\(getuid())/com.zhanghangshuo.videowallpaper"]
            p.standardError = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
        }
        libraryWC?.reload()
        Analytics.shared.track("autostart_toggle", ["on": on])
    }

    /// 让用户贴一条链接（剪贴板里已经有链接就直接填好）
    @objc func promptLink() {
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
        field.placeholderString = "https://…（B 站、YouTube 等）"
        field.font = .systemFont(ofSize: 12.5)
        if let clip = NSPasteboard.general.string(forType: .string),
           Downloader.looksLikeLink(clip) {
            // 剪贴板里可能是「标题 + 链接」一整段，只填链接本身
            field.stringValue = Downloader.extractLink(clip)
        }

        let alert = NSAlert()
        alert.messageText = "粘贴视频链接"
        alert.informativeText = "下载后会自动去跳帧、按屏幕比例裁切、做成无缝循环，"
            + "完成后存进壁纸库，由你自己挑什么时候换上。"
        alert.accessoryView = field
        alert.addButton(withTitle: "开始处理")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Downloader.looksLikeLink(text) else {
            NSSound.beep()
            showError("这看起来不像是一条视频链接。")
            return
        }
        importLink(text)
    }

    /// 全自动：下载 → 优化 → 入库 → 设成壁纸
    /// - Parameter background: true 表示从面板里发起的，全程不出窗口，
    ///   进度写回面板那条链接框；壁纸库窗口只在用户自己点的时候才开。
    func importLink(_ link: String, background: Bool = false) {
        guard !isDownloading else { NSSound.beep(); return }
        // 埋点只记站名和耗时，链接原文不上报
        let origin = ImportOrigin.link(provider: Analytics.provider(for: link), started: Date())
        // 图片直链（右键「复制图片地址」得到的 https://…/xxx.png 之类）单独走一条路：
        // 以前这类链接会被当成「网页壁纸」丢给 WKWebView，加载成网页里的图——
        // 能不能成完全取决于 WebView 认不认这张图、有没有被站点拦，于是「有的能有的不能」。
        // 现在按扩展名识别出来，直接用 URLSession 下原图，交给 importStillImage 做成静态壁纸。
        if Self.looksLikeImageLink(link) {
            importImageLink(link, background: background, origin: origin)
            return
        }
        // 非视频站链接（网页、Shadertoy、在线播放页）：网页壁纸，不下载直接入库
        if WebStreams.isWebCandidate(link) {
            addWebWallpaper(link, background: background, origin: origin)
            return
        }
        guard let tool = Downloader.ytdlpURL else {
            if background {
                menuPanel?.showImportDone("这个版本没带视频解析组件（yt-dlp）", isError: true)
            } else {
                showError("这个版本没带视频解析组件（yt-dlp），只能手动把下载好的视频拖进来。")
            }
            trackImport(origin, ok: false, error: NSError(domain: "Transcoder", code: 2))
            return
        }
        guard let ffmpeg = Transcoder.ffmpegURL else {
            if background {
                menuPanel?.showImportDone("找不到视频处理组件（ffmpeg）", isError: true)
            } else {
                showError("找不到视频处理组件（ffmpeg）。")
            }
            trackImport(origin, ok: false, error: NSError(domain: "Transcoder", code: 2))
            return
        }

        isDownloading = true
        updateStatusItem()   // 果冻切到"忙"的晃法
        if background {
            menuPanel?.showImportProgress("正在解析链接…")
        } else {
            showLibrary()
            libraryWC?.setBusy(true, progress: 0, text: "正在解析链接…")
        }
        // 贴链接后的反馈只放在壁纸库 / 菜单面板里，桌面上不放任何浮层
        // （用户 2026-12-05 明确要求：桌面上不要常驻 UI）。

        // 秒播快车道：B 站走官方接口，实测 0.3 秒拿到低清完整 mp4、1.1 秒出第一帧，
        // 比 yt-dlp 解析（8~9 秒）快一个数量级。
        // yt-dlp 那条老路照旧跑 —— 正式壁纸要高清、要覆盖所有站点，
        // 两条路并行，谁先能播谁先上桌面（beginPreview 内部会挡住重复接管）。
        if BilibiliFastPreview.isBilibiliLink(link) {
            BilibiliFastPreview.resolve(link: link) { [weak self] src in
                guard let self, let src else { return }
                DispatchQueue.main.async { self.beginPreview(src) }
            }
        }

        // 下载主体抽到 startDownload 里：暂停后「继续」要复用它（同一个临时目录才能续传）
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("vw-dl-\(UUID().uuidString)")
        startDownload(link: link, tool: tool, ffmpeg: ffmpeg, tmp: tmp,
                      background: background, origin: origin, isResume: false)
    }

    /// 判断是不是「图片直链」。
    /// 三种常见形态都要认，否则就会出现「有的链接能做成、有的不能」：
    ///   1. 扩展名在 path 上：`https://img.x.com/a.png`（最常见）
    ///   2. 扩展名写在 query 里：`https://cn.bing.com/th?id=xxx.jpg`（CDN 常见）
    ///   3. path 里带扩展名但后面跟了参数：`/a.png?w=1`
    static func looksLikeImageLink(_ link: String) -> Bool {
        let trimmed = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              url.scheme == "http" || url.scheme == "https" else { return false }
        // 1) path 扩展名
        let ext = url.pathExtension.lowercased()
        if Transcoder.imageExts.contains(ext) { return true }
        // 2) 扩展名写在 query 里（?id=xxx.jpg / ?url=…/a.png）
        let lower = trimmed.lowercased()
        if let q = lower.firstIndex(of: "?") {
            let query = String(lower[q...])
            for e in Transcoder.imageExts where query.contains(".\(e)") { return true }
        }
        // 3) path 里某段以图片扩展名结尾（如 /a.png/b 这类少见形态）
        for seg in url.pathComponents where Transcoder.imageExts.contains(
            (seg as NSString).pathExtension.lowercased()) { return true }
        return false
    }

    /// 图片直链导入：URLSession 下原图 → importStillImage 做成静态壁纸。
    /// 不再依赖 WKWebView 渲染，所以不受「站点禁止内嵌 / 图片格式 WebView 不认」影响，
    /// 同一张图的链接每次都能做成壁纸。
    private func importImageLink(_ link: String, background: Bool, origin: ImportOrigin) {
        guard let ffmpeg = Transcoder.ffmpegURL else {
            let msg = "找不到图片处理组件（ffmpeg）"
            if background { menuPanel?.showImportDone(msg, isError: true) } else { showError(msg) }
            trackImport(origin, ok: false, error: NSError(domain: "Transcoder", code: 2))
            return
        }
        isDownloading = true
        updateStatusItem()
        if background {
            menuPanel?.showImportProgress("正在下载图片…")
        } else {
            showLibrary()
            libraryWC?.setBusy(true, progress: 0, text: "正在下载图片…")
        }

        // 图片站点大多按 Referer / UA 放行，带上浏览器 UA 更稳；不发送 Referer 以免被当成盗链
        var req = URLRequest(url: URL(string: link.trimmingCharacters(in: .whitespacesAndNewlines))!)
        req.timeoutInterval = 30
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
                     + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
                     forHTTPHeaderField: "User-Agent")
        req.setValue("image/avif,image/webp,image/png,image/*,*/*;q=0.8",
                     forHTTPHeaderField: "Accept")

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("vw-img-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        URLSession.shared.dataTask(with: req) { [weak self] data, resp, err in
            guard let self else { return }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            // 从响应里推一个靠谱的扩展名：Content-Type 优先，其次 URL 自带
            let mime = ((resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            let urlExt = URL(string: link)?.pathExtension.lowercased() ?? ""
            let ext: String = {
                if mime.contains("webp") { return "webp" }
                if mime.contains("png") { return "png" }
                if mime.contains("jpeg") || mime.contains("jpg") { return "jpg" }
                if mime.contains("heic") || mime.contains("heif") { return "heic" }
                if mime.contains("gif") { return "gif" }
                if !urlExt.isEmpty { return urlExt }
                return "jpg"
            }()

            func fail(_ msg: String) {
                try? FileManager.default.removeItem(at: tmp)
                DispatchQueue.main.async {
                    self.isDownloading = false
                    self.updateStatusItem()
                    if !background { self.libraryWC?.setBusy(false, progress: 0, text: "") }
                    // 失败时把果冻的进度收掉，恢复成普通的橙色
                    MenuBarSway.shared.setProgress(nil)
                    self.trackImport(origin, ok: false,
                                     error: NSError(domain: "Transcoder", code: 5,
                                                    userInfo: [NSLocalizedDescriptionKey: msg]))
                    if background, self.menuPanel?.isShown == true {
                        self.menuPanel?.showImportDone(msg, isError: true)
                    } else {
                        self.showError(msg)
                    }
                }
            }

            guard err == nil, (200..<300).contains(code), let data, !data.isEmpty else {
                fail("这张图没下载下来（HTTP \(code)），链接可能失效或需要登录")
                return
            }
            // 有些服务器返回 200 但给的是错误页 HTML / JSON，落盘后用 ImageIO 试解一次最保险
            let file = tmp.appendingPathComponent("image.\(ext)")
            do {
                try data.write(to: file)
            } catch {
                fail("图片写入失败：\(error.localizedDescription)")
                return
            }
            guard Self.isDecodableImage(file) else {
                fail("这个链接下到的不是可用图片（可能是网页或需要登录），换一个图片地址试试")
                return
            }
            DispatchQueue.main.async {
                self.isDownloading = false
                if !background { self.libraryWC?.setBusy(false, progress: 0, text: "") }
                // 交给同一条优化流水线，按扩展名自动走 importStillImage
                self.enqueueImport(file, background: background, origin: origin)
                self.updateStatusItem()
            }
        }.resume()
    }

    /// 用 ImageIO 试解一次，判断落盘文件是不是真的图片。
    /// 防止服务器返回「200 + HTML 验证页」被当成图片喂进转码。
    static func isDecodableImage(_ url: URL) -> Bool {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
        return CGImageSourceCreateImageAtIndex(src, 0, nil) != nil
            || CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 512,
            ] as CFDictionary) != nil
    }

    /// 下载一条链接到指定目录。抽成独立方法是为了「暂停 → 继续」能复用：
    /// 续传的关键是**同一个目录**（yt-dlp 靠目录里的 .part 判断从哪儿接着下）。
    /// - Parameter isResume: true 表示这是暂停后继续，进度文案会写成「继续下载」。
    private func startDownload(link: String, tool: URL, ffmpeg: URL, tmp: URL,
                               background: Bool, origin: ImportOrigin, isResume: Bool) {
        // 秒播快车道：B 站走官方接口，实测 0.3 秒拿到低清完整 mp4、1.1 秒出第一帧，
        // 比 yt-dlp 解析（8~9 秒）快一个数量级。
        // 续传时不再走快车道：桌面已经由暂停时还原过，别再抢一次。
        if !isResume, BilibiliFastPreview.isBilibiliLink(link) {
            BilibiliFastPreview.resolve(link: link) { [weak self] src in
                guard let self, let src else { return }
                DispatchQueue.main.async { self.beginPreview(src) }
            }
        }

        let dl = Downloader(tool: tool)
        activeDownloader = dl
        importPaused = false
        // 记下续传现场：暂停后「继续」要靠链接 + 同一个目录把 .part 接上
        pausedLink = link
        pausedTmpDir = tmp
        pausedBackground = background
        pausedOrigin = origin
        currentStageProgress = isResume ? currentStageProgress : 0
        // 忙碌时给「暂停」入口（暂停后变成「继续 / 删除」）
        libraryWC?.setBusyPauseHandler(
            pause: { [weak self] in self?.pauseCurrentImport() },
            resume: { [weak self] in self?.resumePausedImport() },
            discard: { [weak self] in self?.discardPausedImport() })
        menuPanel?.setImportPauseHandler(
            onPause: { [weak self] in self?.pauseCurrentImport() },
            onResume: { [weak self] in self?.resumePausedImport() },
            onDiscard: { [weak self] in self?.discardPausedImport() })
        dl.onStage = { [weak self] s in
            guard let self, !self.importPaused, !self.importCancelled else { return }
            if background {
                self.menuPanel?.showImportProgress(s)
            } else {
                self.libraryWC?.setBusy(true, progress: 0, text: self.stageText(s, paused: false))
            }
        }
        dl.onProgress = { [weak self] p in
            guard let self, !self.importPaused, !self.importCancelled else { return }
            self.currentStageProgress = p
            let text = isResume
                ? "继续下载（\(Int(p * 100))%）…"
                : "正在下载（\(Int(p * 100))%）…"
            if background {
                self.menuPanel?.showImportProgress(text, progress: p)
            } else {
                self.libraryWC?.setBusy(true, progress: p, text: text)
            }
            // 秒播放：下载进度同步给右下角浮层。
            // 进度值不管有没有预览都要记：预览可能在下载到一半时才接管桌面
            self.previewProgress = p
            // 菜单栏那颗果冻当进度条用：从下往上填，填满就该好了。
            // 只填到 92% —— 后面还有一段转码，填满变橙会让人以为已经完事。
            MenuBarSway.shared.setProgress(min(0.92, p))
        }
        // 秒播放：直链解析出来就把桌面接管过去，用户不用干等下载 + 转码
        if !isResume {
            dl.onResolved = { [weak self] src in
                self?.beginPreview(src)
            }
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                let file = try dl.fetch(link, into: tmp, ffmpeg: ffmpeg)
                DispatchQueue.main.async {
                    self.activeDownloader = nil
                    // 用户暂停 / 删除：暂停要**保留** tmp（.part 在里面，续传靠它），
                    // 删除已经由 discardPausedImport 清理过，这里不要重复删。
                    if self.importPaused || self.importCancelled {
                        self.isDownloading = false
                        self.updateStatusItem()
                        return
                    }
                    self.isDownloading = false
                    if !background { self.libraryWC?.setBusy(false, progress: 0, text: "") }
                    // 剩下的交给同一条优化流水线，同样不许弹窗
                    self.enqueueImport(file, background: background, origin: origin)
                    self.updateStatusItem()
                }
            } catch {
                // 取消/暂停：保留 tmp（续传需要 .part），只在真失败时清理
                let isPause = error is Downloader.Cancelled
                if !isPause { try? FileManager.default.removeItem(at: tmp) }
                if isPause || self.importPaused || self.importCancelled {
                    DispatchQueue.main.async {
                        self.activeDownloader = nil
                        self.isDownloading = false
                        self.updateStatusItem()
                        return
                    }
                    return
                }
                if ProcessInfo.processInfo.environment["VW_PREVIEW_TEST"] != nil {
                    print("[preview-dbg] 下载失败：\(error.localizedDescription)")
                }
                DispatchQueue.main.async {
                    self.isDownloading = false
                    self.updateStatusItem()
                    self.trackImport(origin, ok: false, error: error)
                    if !background { self.libraryWC?.setBusy(false, progress: 0, text: "") }
                    // 没下成就别让果冻一直卡在半截
                    MenuBarSway.shared.setProgress(nil)
                    // 秒播放：下砸了就收摊，桌面回到原来的画面
                    if self.previewOwnsDesktop || self.previewPending {
                        self.cancelPendingPreview()
                        self.endPreview(finalVideo: nil)
                    }
                    let text = "没下载下来：\(error.localizedDescription)"
                    if background, self.menuPanel?.isShown == true {
                        self.menuPanel?.showImportDone(text, isError: true)
                    } else {
                        self.showError(error.localizedDescription)
                    }
                }
            }
        }
    }

    /// 网页 / 流媒体壁纸入库：不下载，URL 直接写进 streams.json，库列表立即出现。
    /// 入库不换壁纸（跟视频素材同一条规矩），点缩略图 / 右键「设为壁纸」才换。
    private func addWebWallpaper(_ link: String, background: Bool, origin: ImportOrigin) {
        let item = WebStreams.add(urlString: link)
        // 库里原本空的时候，第一次贴链接就要接管桌面（跟视频导入的例外一致）
        let playing = currentVideo?.lastPathComponent
        videos = Source.load()
        if let playing,
           let i = videos.firstIndex(where: { $0.lastPathComponent == playing }) {
            index = i
        } else if index >= videos.count {
            index = 0
        }
        let newIdx = videos.firstIndex { WebStreams.streamID(of: $0) == item.id }
        var applied = false
        if playing == nil, let i = newIdx {
            index = i
            if !isShowing {
                setEnabled(true, via: "onboarding")
            } else {
                rebuild()
            }
            applied = true
        }
        updateStatusItem()
        libraryWC?.reload()
        trackImport(origin, ok: true, out: nil)
        let note = applied
            ? "已设为壁纸：\(item.name)"
            : "已加入壁纸库：\(item.name)（网页壁纸）"
        if background {
            menuPanel?.showImportDone(note)
        } else {
            libraryWC?.setBusy(false, progress: 1, text: note)
        }
        Analytics.shared.track("web_wallpaper_add", ["applied": applied])
    }

    private func showError(_ text: String) {
        let a = NSAlert()
        a.messageText = "没能完成"
        a.informativeText = text
        a.alertStyle = .warning
        a.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }

    // MARK: 导入

    func importFiles(_ urls: [URL], background: Bool = false) {
        guard !urls.isEmpty else { return }
        let now = Date()
        for u in urls {
            importQueue.append((url: u, background: background, origin: .local(started: now)))
        }
        // 后台（面板里贴链接）进来的不翻窗，用户点了壁纸库才翻
        if !background { showLibrary() }
        pumpImport()
    }

    /// 已经拿到本地文件的（链接下载完成）也走同一条队列，只是来源不同
    private func enqueueImport(_ url: URL, background: Bool, origin: ImportOrigin) {
        importQueue.append((url: url, background: background, origin: origin))
        if !background { showLibrary() }
        pumpImport()
    }

    /// 导入结果埋点：ok / ms / err / 分档，**不含文件名与链接**
    private func trackImport(_ origin: ImportOrigin, ok: Bool, error: Error? = nil, out: URL? = nil) {
        let ms = max(0, Int(Date().timeIntervalSince(origin.startedAt) * 1000))
        switch origin {
        case .link(let provider, _):
            var p: [String: Any] = ["provider": provider, "ok": ok, "ms": ms]
            if !ok {
                p["err"] = Analytics.errCode(error
                    ?? NSError(domain: "Transcoder", code: 0))
            }
            Analytics.shared.track("import_link", p)
        case .local:
            var p: [String: Any] = ["ok": ok, "ms": ms]
            if !ok {
                p["err"] = Analytics.errCode(error
                    ?? NSError(domain: "Transcoder", code: 0))
            } else if let out {
                let dur = GalleryThumb.info(for: out).duration
                let size = (try? out.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                p["dur_bucket"] = Analytics.durBucket(dur)
                p["size_bucket"] = Analytics.sizeBucket(size)
            }
            Analytics.shared.track("import_local", p)
        }
    }

    // MARK: 暂停 / 继续 / 删除

    /// 暂停导入或下载：停在当前进度，保留现场（下载的 .part、待转码的临时文件），
    /// 由用户决定「继续」还是「删除」。用户的诉求原话：
    /// 「点击暂停的时候，它会停在那个进度，然后你可以在那边选择是删除还是继续」。
    func pauseCurrentImport() {
        // 这个 guard 只管「能不能进入暂停的导入状态」，**不能挡住预览清理**。
        // 早先写成 `guard ... else { return }` 时：导入已经结束（isImporting/isDownloading
        // 都是 false）但桌面播放器还活着，点暂停就什么都不做 —— 声音照放
        // （2026-12-10 实测复现：暂停后 players=1 rate=1.0 仍在播）。
        let canPauseImport = (isImporting || isDownloading) && !importPaused
        guard canPauseImport || hasPreviewArtifact else { return }
        guard canPauseImport else {
            // 只是有预览残留：收摊就完事，不改导入状态
            cancelPendingPreview()
            endPreview(finalVideo: nil, restoreIndex: true)
            teardown()
            if isShowing { rebuild() }
            updateStatusItem()
            return
        }
        importPaused = true
        pausedStage = isDownloading ? .download : .transcode
        pausedProgress = currentStageProgress
        // 杀进程但**不删目录**：下载靠 .part 续传，转码靠原文件重来
        activeDownloader?.cancel()
        activeTranscoder?.cancel()
        activeDownloader = nil
        activeTranscoder = nil
        isDownloading = false
        isImporting = false
        // 暂停就把桌面还回去：别让用户盯着一个停住不动的预览。
        // **条件里必须带上 previewWarmPlayer**：预热播放器是真正在拉远端流的那一个，
        // 它的生命周期和另外三个标志不完全同步（pending 被置回 false 后 warm 还活着）。
        // 只判那三个标志会漏掉「有个播放器在后台放声」的情况
        // （2026-12-10 用户反馈：点暂停后点什么都出声，桌面却是对的）。
        if hasPreviewArtifact {
            cancelPendingPreview()
            endPreview(finalVideo: nil, restoreIndex: true)
        } else {
            // 没有任何预览痕迹，但播放器还在跑：兜底整栈停一遍。
            // 顺手把音量压死，确保这一下之后绝不出声。
            teardown()
            if isShowing { rebuild() }
        }
        MenuBarSway.shared.setProgress(nil)
        let pct = Int((pausedProgress * 100).rounded())
        let stageName = pausedStage == .download ? "下载" : "处理"
        let text = "已暂停（\(stageName) \(pct)%）"
        if libraryWC?.window?.isVisible == true {
            libraryWC?.setBusyPaused(text)
        } else {
            // 不再在文字里堆操作提示：面板右侧已经有两个真按钮了
            menuPanel?.showImportPaused(text)
        }
        updateStatusItem()
    }

    /// 暂停后点「继续」：下载接着断点续传，转码从头重来（ffmpeg 不支持中途续）。
    func resumePausedImport() {
        guard importPaused else { return }
        switch pausedStage {
        case .download:
            // 命令行测试环境 Bundle 里没有 bin/，用 App 真实路径兜底（正式 App 会走 Bundle）
            let toolFallback = Downloader.ytdlpURL
                ?? URL(fileURLWithPath: "/Applications/Dòng.app/Contents/Resources/bin/yt-dlp")
            let ffmpegFallback = Transcoder.ffmpegURL
                ?? URL(fileURLWithPath: "/Applications/Dòng.app/Contents/Resources/bin/ffmpeg")
            guard let link = pausedLink, let tmp = pausedTmpDir,
                  (Downloader.ytdlpURL != nil || FileManager.default.isExecutableFile(
                    atPath: toolFallback.path)),
                  (Transcoder.ffmpegURL != nil || FileManager.default.isExecutableFile(
                    atPath: ffmpegFallback.path)) else {
                importPaused = false
                discardPausedImport()
                return
            }
            importPaused = false
            importCancelled = false
            isDownloading = true
            updateStatusItem()
            if !pausedBackground {
                libraryWC?.setBusy(true, progress: pausedProgress, text: "继续下载…")
            } else {
                menuPanel?.showImportProgress("继续下载…", progress: pausedProgress)
            }
            startDownload(link: link, tool: Downloader.ytdlpURL ?? toolFallback,
                          ffmpeg: Transcoder.ffmpegURL ?? ffmpegFallback, tmp: tmp,
                          background: pausedBackground, origin: pausedOrigin ?? ImportOrigin.link(
                            provider: Analytics.provider(for: link), started: Date()),
                          isResume: true)
        case .transcode:
            // 转码不能续：重新排进队列，从头转一遍（本地文件，通常几十秒）
            guard let src = pausedSourceFile else {
                importPaused = false
                discardPausedImport()
                return
            }
            importPaused = false
            importCancelled = false
            let bg = pausedBackground
            let origin = pausedOrigin ?? ImportOrigin.local(started: Date())
            if !bg { libraryWC?.setBusy(true, progress: 0, text: "重新处理…") }
            enqueueImport(src, background: bg, origin: origin)
        }
        pausedLink = nil
        pausedTmpDir = nil
        pausedSourceFile = nil
        pausedOrigin = nil
    }

    /// 暂停后点「删除」：清掉临时文件与半成品，彻底收摊。
    func discardPausedImport() {
        importPaused = false
        importCancelled = true
        // 删除必须把桌面还回去：预览那条远端流正在桌面上播，
        // 不收的话用户会看到「删掉了但视频还挂在桌面、切别的壁纸也切不走」
        // （2026-12-10 用户实测到）。
        if previewOwnsDesktop || previewPending || previewSource != nil {
            cancelPendingPreview()
            endPreview(finalVideo: nil, restoreIndex: true)
        }
        if let tmp = pausedTmpDir {
            try? FileManager.default.removeItem(at: tmp)
        }
        if let src = pausedSourceFile, src.path.contains("/vw-dl-") {
            try? FileManager.default.removeItem(at: src.deletingLastPathComponent())
        }
        pausedLink = nil
        pausedTmpDir = nil
        pausedSourceFile = nil
        pausedOrigin = nil
        importQueue.removeAll()
        isDownloading = false
        isImporting = false
        MenuBarSway.shared.setProgress(nil)
        if libraryWC?.window?.isVisible == true {
            libraryWC?.setBusy(false, progress: 0, text: "已删除")
        } else {
            menuPanel?.showImportDone("已删除", isError: false)
        }
        updateStatusItem()
    }

    /// 直接取消（不保留现场）：留着给「设置里关掉」这类场景，语义是彻底放弃。
    func cancelCurrentImport() {
        guard isImporting || isDownloading || importPaused || !importQueue.isEmpty else { return }
        pausedTmpDir = nil
        pausedSourceFile = nil
        discardPausedImport()
    }

    private func stageText(_ s: String, paused: Bool) -> String {
        paused ? "\(s)（已暂停）" : s
    }

    private func pumpImport() {
        guard !isImporting, !importQueue.isEmpty else { return }
        guard let ffmpeg = Transcoder.ffmpegURL else {
            libraryWC?.setBusy(false, progress: 0, text: "找不到视频处理组件（ffmpeg），无法优化视频")
            menuPanel?.showImportDone("找不到视频处理组件（ffmpeg）", isError: true)
            importQueue.removeAll()
            updateStatusItem()
            return
        }
        isImporting = true
        updateStatusItem()
        let item = importQueue.removeFirst()
        let src = item.url
        // 这一条是不是后台来的：是就不许开窗，进度只写面板
        let quiet = item.background
        let origin = item.origin
        let tc = Transcoder(ffmpeg: ffmpeg)
        activeTranscoder = tc
        importCancelled = false
        // 转码阶段暂停后「继续」= 用这个源文件从头重转
        pausedSourceFile = src
        pausedBackground = quiet
        pausedOrigin = origin
        currentStageProgress = 0
        libraryWC?.setBusyPauseHandler(
            pause: { [weak self] in self?.pauseCurrentImport() },
            resume: { [weak self] in self?.resumePausedImport() },
            discard: { [weak self] in self?.discardPausedImport() })
        menuPanel?.setImportPauseHandler(
            onPause: { [weak self] in self?.pauseCurrentImport() },
            onResume: { [weak self] in self?.resumePausedImport() },
            onDiscard: { [weak self] in self?.discardPausedImport() })
        let label = src.lastPathComponent
        // 进度只说给"正在看的那一扇"：面板开着就说面板，否则说库窗口那条胶囊。
        // Transcoder 的回调可能在后台线程，面板是 AppKit 视图，必须回主线程再动。
        let report: (String, Double) -> Void = { [weak self] text, p in
            let apply = {
                guard let self else { return }
                // 已暂停 / 已取消：进程可能还要过一会儿才真正退出，
                // 这期间它会继续吐 stage 回调。一律忽略，否则界面会被反复刷回忙碌态，
                // 用户看到的就是「点了暂停却卡在中间、进度条不动」。
                guard !self.importPaused, !self.importCancelled else { return }
                if quiet {
                    self.menuPanel?.showImportProgress(text, progress: p)
                } else {
                    self.libraryWC?.setBusy(true, progress: p, text: text)
                }
            }
            if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
        }
        report("正在优化 \(label)…", 0)
        tc.onProgress = { p in report("正在优化 \(label)（\(Int(p * 100))%）", p) }
        tc.onStage = { s in report("\(label)：\(s)", 0) }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                // 图片走独立分支：做成画面完全静止的壁纸，不套视频那套去跳帧 / 去片尾 / 掐黑场
                let out: URL
                if Transcoder.imageExts.contains(src.pathExtension.lowercased()) {
                    out = try tc.importStillImage(source: src, into: Source.libraryDir)
                } else {
                    // 只有「从链接下载来的素材」才自动裁片尾卡（常带作者片尾/水印）；
                    // 用户自己拖进来 / 选的本地文件，片尾就是内容的一部分，一律不裁，
                    // 否则会出现「只截取了一部分视频」的问题。
                    var fromLink = false
                    if case .link = origin { fromLink = true }
                    out = try tc.importVideo(source: src, into: Source.libraryDir,
                                             autoTrimIntroOutro: fromLink)
                }
                DispatchQueue.main.async {
                    self.activeTranscoder = nil
                    // 用户已取消：产物直接扔掉，不入库、不上桌面
                    if self.importCancelled {
                        try? FileManager.default.removeItem(at: out)
                        if src.path.contains("/vw-dl-") {
                            try? FileManager.default.removeItem(at: src.deletingLastPathComponent())
                        }
                        self.isImporting = false
                        self.pumpImport()
                        return
                    }
                    self.isImporting = false
                    self.pausedSourceFile = nil
                    self.pausedTmpDir = nil
                    self.pausedLink = nil
                    // 导入收尾：果冻填满 → 回到平时的橙色，表示「加好了」
                    MenuBarSway.shared.setProgress(nil)
                    // 链接下载来的临时目录，入库后就删掉，别占地方
                    if src.path.contains("/vw-dl-") {
                        try? FileManager.default.removeItem(at: src.deletingLastPathComponent())
                    }
                    // 下载归下载，换壁纸归换壁纸：新素材只入库，绝不替用户把桌面换掉，
                    // 他点了缩略图（面板）或右键「设为壁纸」（库）才换。
                    // 唯一例外：库里原本一张都没有，这时候不换就是一片黑。
                    let playing = self.currentVideo?.lastPathComponent
                    self.videos = Source.load()
                    if let playing,
                       let i = self.videos.firstIndex(where: { $0.lastPathComponent == playing }) {
                        self.index = i
                    } else if self.index >= self.videos.count {
                        self.index = 0
                    }
                    let newIndex = self.videos.firstIndex {
                        $0.lastPathComponent == out.lastPathComponent
                    }
                    var applied = false
                    if playing == nil, let i = newIndex {
                        self.index = i
                        if !self.isShowing {
                            self.setEnabled(true, via: "onboarding")
                        } else {
                            self.rebuild()
                            self.pushLockScreen()
                        }
                        applied = true
                    }
                    // 秒播放收尾：刚才桌面上播的是远端直链，现在换成处理好的正式壁纸。
                    // 这是唯一一处「新素材主动上桌面」—— 因为桌面本来就是预览占着的，
                    // 还回去不算替用户做决定。
                    // 预览还没接管桌面（远端流没拉起来）也走这里：用户贴这条链接
                    // 就是想看它，那就让正式壁纸顶上去。
                    if self.previewOwnsDesktop || self.previewPending {
                        // 顺序有讲究：先取预览播到哪，再收摊。
                        // endPreview 会把预览状态清掉，那时候就取不到了。
                        let ratio = self.capturePreviewRatio()
                        if ProcessInfo.processInfo.environment["VW_PREVIEW_TEST"] != nil {
                            print("[preview-dbg] 导入完成收尾：owns=\(self.previewOwnsDesktop) pending=\(self.previewPending) ratio=\(ratio.map { String(format: "%.3f", $0) } ?? "nil") out=\(out.lastPathComponent) idx=\(self.index) videos=\(self.videos.count)")
                        }
                        self.endPreview(finalVideo: nil, restoreIndex: false)
                        self.applyFinalWallpaper(out, startRatio: ratio)
                        if ProcessInfo.processInfo.environment["VW_PREVIEW_TEST"] != nil {
                            print("[preview-dbg] 收尾后：preview=\(self.previewSource != nil) idx=\(self.index) 播=\(self.currentName)")
                        }
                    }
                    self.updateStatusItem()
                    self.libraryWC?.reload()
                    // 导入成功埋点：只有成败、耗时、档位，没有文件名
                    self.trackImport(origin, ok: true, out: out)
                    // 面板开着：把刚存好的那张滚进可见范围，省得在一排缩略图里找
                    if self.menuPanel?.isShown == true {
                        if let i = newIndex, !applied {
                            self.menuPanel?.revealThumb(i, data: self.makePanelData())
                        } else {
                            self.menuPanel?.refresh(self.makePanelData())
                        }
                    }
                    if quiet {
                        // 后台生成：工作已经做完了，只在面板那一条框里报个结论
                        let name = out.deletingPathExtension().lastPathComponent
                        print("[import] saved=\(out.lastPathComponent) applied=\(applied) "
                              + "playing=\(playing ?? "nil") index=\(self.index) videos=\(self.videos.count)")
                        self.menuPanel?.showImportDone(
                            applied ? "已换成「\(name)」" : "已存好「\(name)」，点一下才换")
                    } else {
                        let note = applied
                            ? "已设为壁纸：\(out.lastPathComponent)"
                            : "已加入壁纸库：\(out.lastPathComponent)（右键「设为壁纸」才换）"
                        self.libraryWC?.setBusy(false, progress: 1, text: note)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                            guard let self, !self.isImporting else { return }
                            self.libraryWC?.setBusy(false, progress: 0, text: "")
                        }
                    }
                    self.pumpImport()
                }
            } catch {
                if ProcessInfo.processInfo.environment["VW_PREVIEW_TEST"] != nil {
                    print("[preview-dbg] 转码失败：\(error.localizedDescription) | \(String(describing: error))")
                }
                // 用户主动取消：静默收摊，不报错、不埋点失败
                if error is Transcoder.Cancelled || self.importCancelled {
                    DispatchQueue.main.async {
                        self.activeTranscoder = nil
                        self.isImporting = false
                        self.updateStatusItem()
                        self.pumpImport()
                    }
                    return
                }
                DispatchQueue.main.async {
                    self.activeTranscoder = nil
                    self.isImporting = false
                    self.trackImport(origin, ok: false, error: error)
                    // 处理失败：果冻收掉进度，别卡在半截
                    MenuBarSway.shared.setProgress(nil)
                    // 秒播放：处理失败就把预览收掉，桌面回到原来的画面
                    if self.previewOwnsDesktop || self.previewPending {
                        self.cancelPendingPreview()
                        self.endPreview(finalVideo: nil)
                    }
                    let text = "「\(label)」处理失败：\(error.localizedDescription)"
                    if quiet {
                        self.menuPanel?.showImportDone(text, isError: true)
                    } else {
                        self.libraryWC?.setBusy(false, progress: 0, text: text)
                    }
                    self.updateStatusItem()
                    self.pumpImport()
                }
            }
        }
    }

    @objc private func toggleShow() {
        setEnabled(!isShowing, via: "menu")
    }

    /// 统一的启用 / 关闭入口：面板、设置窗口、切换壁纸都走这里
    /// - Parameter via: 埋点口径，只允许 onboarding / menu / settings
    private func setEnabled(_ on: Bool, via: String = "menu") {
        let changed = isShowing != on
        // 关掉壁纸时预览一并收掉：用户已经不要桌面动起来了，别等下载完再抢回来
        if !on, previewSource != nil || previewPending {
            cancelPendingPreview()
            endPreview(finalVideo: nil)
        }
        isShowing = on
        UserDefaults.standard.set(on, forKey: "wallpaperEnabled")
        isPaused = false
        // 清掉旧的自动暂停原因，并让策略强制重判：
        // 否则内部还记着旧原因，条件没变时不会再触发一次暂停，新重建的 player 就会一直播。
        autoPauseReason = nil
        if on {
            rebuild()
            pushLockScreen()
        } else {
            teardown()
            // 关掉就把系统壁纸还给用户原来那张：否则锁屏/桌面仍停在
            // 我们最后抽的那一帧，等于把他自己的壁纸吃掉了。
            if LockScreen.hasOriginal {
                LockScreen.restoreOriginal()
            }
        }
        playbackPolicy.invalidate()
        updateStatusItem()
        libraryWC?.reload()
        if changed {
            Analytics.shared.track(on ? "wallpaper_enable" : "wallpaper_disable", ["via": via])
        }
    }

    // MARK: 自动暂停（PlaybackPolicy 回调）

    /// 只暂停正在播的 player，不 teardown —— 窗口、图层、循环器原样留着。
    /// 这样全屏游戏切出去再回来是原地续播，不会黑闪一下。
    private func applyAutoPause(_ reason: PlaybackPolicy.Reason) {
        // 不要求 players 非空：开机自启时可能还在锁屏、播放器尚未重建。
        // 这里先把 isPaused 立起来，rebuildBody 末尾的 `isPaused = wasPaused`
        // 会自动把新 player 暂停住，不会漏暂停。
        guard isShowing else { return }
        autoPauseReason = reason
        guard !isPaused else { return }   // 已经停着就别重复 pause
        for p in players { p.pause() }
        for w in webViews { w.pauseMedia() }
        isPaused = true
        updateStatusItem()
    }

    /// 条件解除：从暂停处续播，倍速按用户当前设置恢复
    private func applyAutoResume() {
        guard autoPauseReason != nil else { return }
        autoPauseReason = nil
        if isShowing {
            for p in players {
                p.play()
                p.rate = Float(Tuning.speed)
            }
            for w in webViews { w.resumeMedia() }
            isPaused = false
        }
        updateStatusItem()
    }

    /// 锁屏跟随开关（设置窗口调用）
    private func setLockSync(_ on: Bool) {
        syncLockScreen = on
        UserDefaults.standard.set(on, forKey: "syncLockScreen")
        if on { pushLockScreen() }
        libraryWC?.reload()
        Analytics.shared.track("lock_screen_toggle", ["on": on])
    }

    /// 锁屏动态：把当前视频交给内嵌的 wallpaper extension。
    /// 只部署 + 引导，不碰桌面渲染；失败也只是锁屏退回静态帧。
    private func setDynamicLock(_ on: Bool) {
        DynamicLockScreen.isEnabled = on
        if on {
            if let video = currentVideo, video.isFileURL {
                DynamicLockScreen.deploy(video: video)
                DynamicLockScreen.notifyLibraryChanged()
            }
            guideDynamicLockScreen()
        } else {
            DynamicLockScreen.clear()
            // 关掉后回到「静态帧跟随」，锁屏至少还是当前画面
            if syncLockScreen, let video = currentVideo, video.isFileURL {
                LockScreen.apply(video: video)
            }
        }
        libraryWC?.reload()
        Analytics.shared.track("dynamic_lock_toggle", ["on": on])
    }

    /// 系统壁纸的选择必须由用户在 UI 里点一次，代码设不了。
    private func guideDynamicLockScreen() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "还差一步：在系统设置里选一次"
        alert.informativeText = """
        打开「系统设置 → 墙纸」，滚到「Dòng — 视频壁纸」，选中当前这段视频。

        选好之后锁屏会播放视频，桌面仍由 Dòng 渲染，不会重复解码。
        以后换壁纸时若锁屏不动了，回来重新选一次即可。
        """
        alert.addButton(withTitle: "打开墙纸设置")
        alert.addButton(withTitle: "稍后")
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.Wallpaper-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openLibrary() {
        let dir = Source.libraryDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    /// 同步把云端壁纸落到本地（或删掉本地多余的）之后，重读一遍库并刷新界面。
    /// 走 reloadSources：它已经处理好「正在播的那条没了就退回第一条」。
    @objc private func syncChangedLibrary() {
        reloadSources()
        libraryWC?.reload()
        Analytics.shared.track("sync_applied", ["count": videos.count])
    }

    @objc private func reloadSources() {
        let keep = currentVideo?.lastPathComponent
        videos = Source.load()
        if let keep, let i = videos.firstIndex(where: { $0.lastPathComponent == keep }) {
            index = i
        } else if index >= videos.count {
            index = 0
        }
        if isShowing { rebuild() }
        updateStatusItem()
        pushLockScreen()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

// MARK: - 右键系统菜单

extension AppDelegate: NSMenuDelegate {
    func menuDidClose(_ menu: NSMenu) {
        statusItem?.menu = nil
    }
}

// MARK: - 管理窗口的数据源

extension AppDelegate: WallpaperLibraryDelegate {

    func libraryVideos() -> [URL] { videos }

    func libraryCurrentIndex() -> Int { index }

    func libraryApply(index i: Int) {
        if ProcessInfo.processInfo.environment["VW_CLICK_TEST"] != nil {
            let stack = Thread.callStackSymbols.prefix(7).joined(separator: " | ")
            print("[apply] index=\(i) stack=\(stack)")
        }
        guard i >= 0, i < videos.count else { return }
        let switched = i != index
        index = i
        setEnabled(true, via: "settings")
        // 库里点「设为壁纸」：via=library，跟面板里点缩略图区分开
        if switched {
            Analytics.shared.track("wallpaper_switch", ["via": "library", "lib_n": videos.count])
        }
    }

    func libraryDelete(index i: Int) {
        guard i >= 0, i < videos.count else { return }
        let url = videos[i]
        // 网页壁纸没有文件：从 streams.json 里移除；本地文件照旧进废纸篓
        if let id = WebStreams.streamID(of: url) {
            WebStreams.remove(id: id)
        } else {
            NSWorkspace.shared.recycle([url]) { _, _ in }
        }
        videos.remove(at: i)
        if index > i { index -= 1 }
        if videos.isEmpty {
            index = 0
            setEnabled(false, via: "settings")
        } else {
            index = min(index, videos.count - 1)
            if isShowing {
                rebuild()
                pushLockScreen()
            }
        }
        updateStatusItem()
        libraryWC?.reload()
        // 埋点只记删完还剩几张
        Analytics.shared.track("wallpaper_delete", ["lib_n": videos.count])
    }

    /// 壁纸库内拖动重排。to 是「源移除之后」的插入位置，跟 GalleryView 的算法一致。
    func libraryMove(from: Int, to: Int) {
        guard from != to,
              from >= 0, from < videos.count,
              to >= 0, to < videos.count else { return }
        // 当前正在播的那张按 URL 找回新位置，别让「正在使用」跑到别人身上
        // （dongweb:// 的 path 是空的，不能用 path 比，得整条 URL 比）
        let playing = videos.indices.contains(index) ? videos[index] : nil
        let moved = videos.remove(at: from)
        videos.insert(moved, at: to)
        if let playing, let i = videos.firstIndex(of: playing) {
            index = i
        }
        Source.saveOrder(videos)
        // 轮播队列要按新顺序重建；删壁纸时也是这两步，照抄保证行为一致
        if isShowing {
            rebuild()
            pushLockScreen()
        }
        libraryWC?.reload()
        Analytics.shared.track("wallpaper_reorder", ["from": from, "to": to, "lib_n": videos.count])
    }

    /// 重命名壁纸：只改文件名主体，扩展名保留。
    /// 返回 false 时卡片留在编辑态，用户可以直接改。
    func libraryRename(index i: Int, to rawName: String) -> Bool {
        guard i >= 0, i < videos.count else { return false }
        let old = videos[i]
        // 网页壁纸没有文件可改
        guard old.isFileURL else { return false }

        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        // 空名 / 路径分隔符 / 冒号（Finder 也不允许）一律拒绝
        guard !name.isEmpty,
              !name.contains("/"),
              !name.contains(":"),
              !name.hasPrefix(".") else { return false }

        let ext = old.pathExtension
        let dir = old.deletingLastPathComponent()
        let newURL = dir.appendingPathComponent(name).appendingPathExtension(ext)
        // 先在旧路径上把稳定 id 落盘；moveItem 之后路径就变了。
        let keptAssetID = SyncEngine.captureAssetID(for: old,
                                                    support: Source.support,
                                                    stateKey: LibraryOwner.current)
        // 名字没变不算失败，直接当成功
        if newURL.standardizedFileURL == old.standardizedFileURL { return true }
        // macOS 默认大小写不敏感：只改大小写时 fileExists 会误报「重名」，
        // 这种要放行（走临时名中转，见下面）
        let caseOnlyChange = newURL.path.lowercased() == old.path.lowercased()
        if !caseOnlyChange, FileManager.default.fileExists(atPath: newURL.path) {
            return false   // 同名文件已存在：拒绝，别覆盖别人的壁纸
        }

        do {
            if caseOnlyChange {
                // 先挪到临时名，再落到目标名，绕开大小写不敏感的「同名」判定
                let temp = dir.appendingPathComponent(".vw-rename-\(UUID().uuidString)")
                try FileManager.default.moveItem(at: old, to: temp)
                try FileManager.default.moveItem(at: temp, to: newURL)
            } else {
                try FileManager.default.moveItem(at: old, to: newURL)
            }
        } catch {
            return false
        }

        // 同步身份跟着文件走，不跟名字走。改完名立刻把 id / hash 缓存从旧路径挪过去，
        // 4 秒后的目录监听触发同步时，就会识别成「同一条记录改了名」。
        SyncEngine.noteLocalRename(from: old, to: newURL,
                                   support: Source.support,
                                   stateKey: LibraryOwner.current,
                                   capturedID: keptAssetID)

        // 缩略图缓存跟着改名：磁盘上的 jpg 搬过去，内存里的旧路径清掉
        let thumbOld = GalleryThumb.dir.appendingPathComponent(
            old.deletingPathExtension().lastPathComponent + ".jpg")
        let thumbNew = GalleryThumb.dir.appendingPathComponent(name + ".jpg")
        try? FileManager.default.moveItem(at: thumbOld, to: thumbNew)
        GalleryThumb.forget(old)

        let wasCurrent = (i == index)
        videos[i] = newURL
        if wasCurrent {
            // 正在播的这张文件的 URL 已经失效，记下新名字并重建播放器
            UserDefaults.standard.set(newURL.lastPathComponent, forKey: "currentWallpaperName")
            if isShowing {
                rebuild()
                pushLockScreen()
            }
        }
        Source.saveOrder(videos)
        updateStatusItem()
        libraryWC?.reload()
        Analytics.shared.track("wallpaper_rename", ["lib_n": videos.count])
        return true
    }

    func libraryAdd(urls: [URL]) { importFiles(urls) }
    func libraryAddLink() { promptLink() }

    func libraryImportLink(_ link: String) { importLink(link) }

    func libraryRevealFolder() { openLibrary() }

    func libraryIsEnabled() -> Bool { isShowing }
    func librarySetEnabled(_ on: Bool) { setEnabled(on, via: "settings") }
    func libraryIsLockSync() -> Bool { syncLockScreen }
    func librarySetLockSync(_ on: Bool) { setLockSync(on) }
    func librarySetDynamicLock(_ on: Bool) { setDynamicLock(on) }
    func libraryIsAutostart() -> Bool { isAutostartEnabled }
    func librarySetAutostart(_ on: Bool) { setAutostart(on) }
}

// MARK: - 命令行：VideoWallpaper --import 视频1 [视频2 …]

func runImportCLI(_ paths: [String]) -> Int32 {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    guard let ffmpeg = Transcoder.ffmpegURL else {
        FileHandle.standardError.write("找不到视频处理组件\n".data(using: .utf8)!)
        return 1
    }
    guard !paths.isEmpty else {
        print("用法: VideoWallpaper --import <视频>…")
        return 1
    }
    try? FileManager.default.createDirectory(at: Source.libraryDir, withIntermediateDirectories: true)
    let tc = Transcoder(ffmpeg: ffmpeg)
    var failed = 0
    for p in paths {
        let src = URL(fileURLWithPath: (p as NSString).expandingTildeInPath)
        guard FileManager.default.fileExists(atPath: src.path) else {
            print("跳过（找不到）\(p)")
            failed += 1
            continue
        }
        let info = Transcoder.probe(src)
        let size = info.map { Transcoder.targetSize(for: $0) }
        print("处理 \(src.lastPathComponent)\(info.map { " — \(Int($0.duration))s \($0.width)×\($0.height)" } ?? "")"
              + (size.map { " → \($0.w)×\($0.h)" } ?? ""))
        do {
            // --import 是本地文件入口，和 GUI 拖入同一条规矩：不裁片尾
            let out = try tc.importVideo(source: src, into: Source.libraryDir, autoTrimIntroOutro: false)
            var notes: [String] = []
            if tc.lastHeadTrimmed > 0 { notes.append(String(format: "剪掉片头 %.1f 秒", tc.lastHeadTrimmed)) }
            if tc.lastTrimmed > 0 { notes.append(String(format: "截掉片尾 %.1f 秒", tc.lastTrimmed)) }
            if let wm = tc.lastWatermark { notes.append("抹掉\(wm.corner)角标") }
            print("  完成 \(out.lastPathComponent)"
                  + (notes.isEmpty ? "" : "（" + notes.joined(separator: "、") + "）"))
        } catch {
            print("  失败：\(error.localizedDescription)")
            failed += 1
        }
    }
    return failed == 0 ? 0 : 2
}

// MARK: - 命令行：VideoWallpaper --link 链接1 [链接2 …]

func runLinkCLI(_ links: [String]) -> Int32 {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    guard let ffmpeg = Transcoder.ffmpegURL else {
        FileHandle.standardError.write("找不到 ffmpeg\n".data(using: .utf8)!)
        return 1
    }
    guard !links.isEmpty else {
        print("用法: VideoWallpaper --link <视频链接>…")
        return 1
    }
    try? FileManager.default.createDirectory(at: Source.libraryDir, withIntermediateDirectories: true)

    // 图片直链先处理，不需要 yt-dlp
    var failed = 0
    var videoLinks: [String] = []
    for link in links {
        guard AppDelegate.looksLikeImageLink(link) else {
            videoLinks.append(link)
            continue
        }
        print("链接 \(link)（图片）")
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("vw-img-cli-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        do {
            let file = try fetchImageCLI(link, into: tmp)
            print("  已下载 \(file.lastPathComponent)（\(sizeText(file))）")
            let tc = Transcoder(ffmpeg: ffmpeg)
            tc.callbackQueue = DispatchQueue(label: "vw.cli.progress")
            tc.onStage = { print("  · \($0)") }
            let out = try tc.importStillImage(source: file, into: Source.libraryDir)
            print("  已入库 \(out.lastPathComponent)（\(sizeText(out))）")
            try? FileManager.default.removeItem(at: tmp)
        } catch {
            print("  失败：\(error.localizedDescription)")
            try? FileManager.default.removeItem(at: tmp)
            failed += 1
        }
    }
    if videoLinks.isEmpty { return failed == 0 ? 0 : 2 }

    guard let tool = Downloader.ytdlpURL else {
        FileHandle.standardError.write("找不到 yt-dlp\n".data(using: .utf8)!)
        return 1
    }

    let dl = Downloader(tool: tool)
    for link in videoLinks {
        print("链接 \(link)")
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("vw-dl-cli-\(UUID().uuidString)")
        do {
            let file = try dl.fetch(link, into: tmp, ffmpeg: ffmpeg)
            print("  已下载 \(file.lastPathComponent)（\(sizeText(file))）")
            let tc = Transcoder(ffmpeg: ffmpeg)
            tc.callbackQueue = DispatchQueue(label: "vw.cli.progress")
            tc.onStage = { print("  · \($0)") }
            var lastPct = -1
            tc.onProgress = { p in
                let pct = Int(p * 100)
                // 每 10% 打一行，防止刷屏
                if pct / 10 != lastPct / 10 {
                    lastPct = pct
                    print("  · 进度 \(pct)%")
                }
            }
            let out = try tc.importVideo(source: file, into: Source.libraryDir)
            print("  已入库 \(out.lastPathComponent)（\(sizeText(out))）")
            try? FileManager.default.removeItem(at: tmp)
        } catch {
            print("  失败：\(error.localizedDescription)")
            try? FileManager.default.removeItem(at: tmp)
            failed += 1
        }
    }
    return failed == 0 ? 0 : 2
}

/// CLI 用：同步下载一张图片到 dir，返回落盘路径。与 GUI 的 importImageLink 同样策略
/// （浏览器 UA、Accept 偏好、落盘后 ImageIO 试解）。
func fetchImageCLI(_ link: String, into dir: URL) throws -> URL {
    var req = URLRequest(url: URL(string: link)!) 
    req.timeoutInterval = 30
    req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
                 + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
                 forHTTPHeaderField: "User-Agent")
    req.setValue("image/avif,image/webp,image/png,image/*,*/*;q=0.8",
                 forHTTPHeaderField: "Accept")

    let sem = DispatchSemaphore(value: 0)
    var payload: Data?
    var status = 0
    var mime = ""
    var netErr: Error?
    URLSession.shared.dataTask(with: req) { d, r, e in
        payload = d
        status = (r as? HTTPURLResponse)?.statusCode ?? 0
        mime = ((r as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        netErr = e
        sem.signal()
    }.resume()
    sem.wait()

    if let netErr { throw netErr }
    guard (200..<300).contains(status), let d = payload, !d.isEmpty else {
        throw NSError(domain: "Downloader", code: 1,
                      userInfo: [NSLocalizedDescriptionKey:
                        "这张图没下载下来（HTTP \(status)），链接可能失效或需要登录"])
    }
    let urlExt = URL(string: link)?.pathExtension.lowercased() ?? ""
    let ext: String = {
        if mime.contains("webp") { return "webp" }
        if mime.contains("png") { return "png" }
        if mime.contains("jpeg") || mime.contains("jpg") { return "jpg" }
        if mime.contains("heic") || mime.contains("heif") { return "heic" }
        if mime.contains("gif") { return "gif" }
        return urlExt.isEmpty ? "jpg" : urlExt
    }()
    let file = dir.appendingPathComponent("image.\(ext)")
    try d.write(to: file)
    guard AppDelegate.isDecodableImage(file) else {
        throw NSError(domain: "Downloader", code: 2,
                      userInfo: [NSLocalizedDescriptionKey:
                        "这个链接下到的不是可用图片（可能是网页或需要登录）"])
    }
    return file
}

func sizeText(_ url: URL) -> String {
    let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    return String(format: "%.1f MB", Double(size) / 1_048_576)
}

// MARK: - 命令行：VideoWallpaper --detect 视频…（只看片尾水印检测结果，不转码）

func runDetectCLI(_ paths: [String]) -> Int32 {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    guard let ffmpeg = Transcoder.ffmpegURL else {
        FileHandle.standardError.write("找不到 ffmpeg\n".data(using: .utf8)!)
        return 1
    }
    let tc = Transcoder(ffmpeg: ffmpeg)
    for p in paths {
        let url = URL(fileURLWithPath: (p as NSString).expandingTildeInPath)
        guard let info = Transcoder.probe(url) else {
            print("跳过 \(p)")
            continue
        }
        let t0 = Date()
        let tailInfo = tc.detectEndCard(url: url, duration: info.duration)
        let tail = tailInfo?.end ?? info.duration
        let head = tc.detectHead(url: url, duration: tail)
        let size = Transcoder.targetSize(for: info)
        let wm = tc.detectWatermark(url: url, from: head ?? 0, to: tail, target: size)
        let cost = Date().timeIntervalSince(t0)

        var parts: [String] = []
        parts.append(head.map { String(format: "片头剪到 %.2fs", $0) } ?? "片头不动")
        parts.append(tailInfo.map { String(format: "片尾截到 %.2fs（-%.2fs）", $0.end, $0.removed) } ?? "片尾不动")
        parts.append(wm.map { "角标 \($0.corner) \($0.w)×\($0.h) @(\($0.x),\($0.y))" } ?? "无角标")
        print(String(format: "%@  dur=%.1fs  用时%.2fs\n    → %@",
                     url.lastPathComponent, info.duration, cost,
                     parts.joined(separator: " · ")))
    }
    return 0
}

// MARK: - 命令行：VideoWallpaper --try 视频 输出（跑一遍完整裁剪+模糊，输出到指定文件）

func runTryCLI(input: String, output: String) -> Int32 {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    guard let ffmpeg = Transcoder.ffmpegURL else {
        FileHandle.standardError.write("找不到 ffmpeg\n".data(using: .utf8)!)
        return 1
    }
    let src = URL(fileURLWithPath: (input as NSString).expandingTildeInPath)
    guard let info = Transcoder.probe(src) else { print("读不出视频信息"); return 1 }
    let tc = Transcoder(ffmpeg: ffmpeg)
    tc.callbackQueue = DispatchQueue(label: "vw.try")
    tc.onStage = { print("  · \($0)") }
    let size = Transcoder.targetSize(for: info)

    var tail = info.duration
    if let t = tc.detectEndCard(url: src, duration: info.duration) { tail = t.end }
    var head = 0.0
    if let h = tc.detectHead(url: src, duration: tail) { head = h }
    if tail - head < 3.0 { head = 0 }
    let wm = tc.detectWatermark(url: src, from: head, to: tail, target: size)

    print(String(format: "head=%.2f tail=%.2f 水印=%@", head, tail,
                 wm.map { "\($0.corner) \($0.x),\($0.y) \($0.w)×\($0.h)" } ?? "无"))
    do {
        try tc.transcode(input: src, output: URL(fileURLWithPath: (output as NSString).expandingTildeInPath),
                         info: info, size: size, start: head, end: tail, watermark: wm)
    } catch {
        print("转码失败：\(error.localizedDescription)")
        return 2
    }
    print("完成 \(output)")
    return 0
}

// MARK: - 入口

let arguments = CommandLine.arguments
if let i = arguments.firstIndex(of: "--try"), arguments.count > i + 2 {
    exit(runTryCLI(input: arguments[i + 1], output: arguments[i + 2]))
}
if let i = arguments.firstIndex(of: "--detect") {
    exit(runDetectCLI(Array(arguments[(i + 1)...])))
}
if let i = arguments.firstIndex(of: "--import") {
    exit(runImportCLI(Array(arguments[(i + 1)...])))
}
if let i = arguments.firstIndex(of: "--link") {
    exit(runLinkCLI(Array(arguments[(i + 1)...])))
}

/// 后台程序（无菜单栏）也要挂一份「编辑」菜单，
/// 否则文本框里的 ⌘C / ⌘V / ⌘A 没有 responder 处理，等于失灵。
func installEditMenu() {
    let main = NSMenu()
    let editItem = NSMenuItem()
    main.addItem(editItem)

    let edit = NSMenu(title: "编辑")
    edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
    edit.addItem(.separator())
    edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    edit.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    for item in edit.items { item.target = nil }

    editItem.submenu = edit
    NSApp.mainMenu = main
}

let app = NSApplication.shared
// stdout 重定向到文件时默认是块缓冲，被 kill 掉的联调实例会丢掉全部日志。
// 改成按行刷新，日志才追得上进程。
setvbuf(stdout, nil, _IOLBF, 0)
let delegate = AppDelegate()
app.delegate = delegate
// 激活策略跟着「极简 / 专业」走：
//   极简（默认）→ .accessory，不占程序坞，只留菜单栏图标
//   专业        → .regular，显示 Dock 图标 + Cmd+Tab，可右键快速换壁纸
// 在 run() 之前定好，避免启动瞬间先闪一个 Dock 图标再消失。
AppMode.applyPolicy()
installEditMenu()
app.run()
