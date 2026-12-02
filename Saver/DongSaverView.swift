import AVFoundation
import Cocoa
import ScreenSaver

/// Dòng 屏保。
///
/// 系统锁屏层只接收壁纸的静态快照（实测 Apple 自家航拍壁纸锁屏后也不动），
/// 所以「锁屏也能看见画面在动」唯一站得住的做法是屏保：
/// 离开电脑后屏保接管整块屏，播放当前壁纸视频，配合「屏保开始后立即要求密码」，
/// 观感等同锁屏动态壁纸。
///
/// 视频来源与主程序保持一致：`~/Library/Application Support/VideoWallpaper/wallpapers/`，
/// 当前选中的文件名记在 `com.zhanghangshuo.dong` 的 `currentWallpaperName`。
@objc(DongSaverView)
final class DongSaverView: ScreenSaverView {

    private var player: AVQueuePlayer?
    private var looper: AVPlayerLooper?
    private var playerLayer: AVPlayerLayer?
    private var currentURL: URL?

    // MARK: - 生命周期

    override init?(frame: NSRect, isPreview: Bool) {
        super.init(frame: frame, isPreview: isPreview)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    /// 屏保跑在系统宿主进程里，没有终端可看。落一行日志到 /tmp，
    /// 排查「列表里能看到但画面不播」时直接 tail 这个文件。
    private static func saverLog(_ message: String) {
        let line = "\(Date()) \(message)\n"
        // 屏保宿主是沙盒进程，/tmp 不可写；落到自己的临时目录里
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("dongsaver.log")
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }

    private func commonInit() {
        Self.saverLog("[init] frame=\(frame) preview=\(isPreview)")
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        // 屏保本身不需要 60fps 重绘：画面由 AVPlayerLayer 自己推进，
        // 这里只是让系统别把屏保当成静止画面去做降频。
        animationTimeInterval = 1.0 / 30.0
        setUpPlayer()
        // 换壁纸后不必重启屏保：切回桌面再进屏保时会重建
        NotificationCenter.default.addObserver(
            self, selector: #selector(willStop),
            name: NSApplication.willResignActiveNotification, object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        player?.pause()
    }

    override var isOpaque: Bool { true }

    @objc private func willStop() {
        player?.pause()
    }

    // MARK: - 播放

    private func setUpPlayer() {
        guard let url = Self.currentWallpaperURL() else {
            Self.saverLog("[player] no video found in library")
            return
        }
        currentURL = url
        Self.saverLog("[player] using \(url.path)")

        let item = AVPlayerItem(url: url)
        let queue = AVQueuePlayer()
        queue.isMuted = true
        queue.actionAtItemEnd = .advance
        // AVPlayerLooper 做无缝循环：不会在接缝处闪一下黑
        let loop = AVPlayerLooper(player: queue, templateItem: item)

        let pl = AVPlayerLayer(player: queue)
        pl.videoGravity = .resizeAspectFill
        pl.frame = bounds
        pl.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        pl.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(pl)

        player = queue
        looper = loop
        playerLayer = pl
    }

    override func startAnimation() {
        super.startAnimation()
        Self.saverLog("[anim] start, player=\(player != nil)")
        player?.play()
    }

    override func stopAnimation() {
        super.stopAnimation()
        Self.saverLog("[anim] stop")
        player?.pause()
    }

    override func animateOneFrame() {
        // 画面推进交给 AVPlayerLayer；这里留空即可。
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer?.frame = bounds
        CATransaction.commit()
    }

    // MARK: - 视频来源

    /// 与主程序共用同一份壁纸库。读不到就退回目录里第一个视频，
    /// 再读不到就让屏保保持黑屏（不 crash，不影响系统解锁）。
    static func currentWallpaperURL() -> URL? {
        let fm = FileManager.default
        let support = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/VideoWallpaper")
        let wallpapers = support.appendingPathComponent("wallpapers")

        var name: String?
        // 主程序是独立进程，偏好落在自己的 domain 里；屏保进程不带这个 domain，
        // 所以两种读法都试一遍。
        if let d = UserDefaults(suiteName: "com.zhanghangshuo.dong") {
            name = d.string(forKey: "currentWallpaperName")
        }
        if name == nil {
            name = UserDefaults.standard.string(forKey: "currentWallpaperName")
        }

        if let n = name, !n.isEmpty {
            let candidate = wallpapers.appendingPathComponent(n)
            if fm.fileExists(atPath: candidate.path) { return candidate }
        }

        // 兜底：按修改时间取最近的那个视频，通常是用户最后导入的
        let extensions = ["mp4", "mov", "m4v"]
        guard let items = try? fm.contentsOfDirectory(
            at: wallpapers,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: .skipsHiddenFiles
        ) else { return nil }

        return items
            .filter { extensions.contains($0.pathExtension.lowercased()) }
            .sorted {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a > b
            }
            .first
    }
}
