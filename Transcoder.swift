import Foundation
import AVFoundation
import Cocoa
import ImageIO

/// 视频自动优化：统一帧率 → 按屏幕比例裁切 → 轻微锐化 → 首尾交叉淡化做成无缝循环 → 压缩
final class Transcoder {

    /// 支持的静态图片格式。用户给图片时不做成会动的视频，直接当静态壁纸用。
    /// GIF 也归到这里：只取第一帧，不做成动画。
    static let imageExts: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "webp", "tiff", "tif", "bmp", "gif"
    ]

    struct Info {
        var duration: Double
        var fps: Double
        var width: Int
        var height: Int
    }

    let ffmpeg: URL
    var onProgress: ((Double) -> Void)?
    var onStage: ((String) -> Void)?
    /// 回调投递队列：GUI 用主线程，命令行没有 run loop，改成后台队列才收得到
    var callbackQueue: DispatchQueue = .main

    init(ffmpeg: URL) { self.ffmpeg = ffmpeg }

    // MARK: 取消

    /// 转码途中用户点了取消：杀掉当前 ffmpeg 进程，后续步骤一路抛 `Cancelled` 收摊。
    /// 转码可能几十秒到几分钟，原来完全没法中断，这是用户明确反馈的问题。
    private let cancelLock = NSLock()
    private var runningProcesses: [Process] = []
    private var cancelled = false

    func cancel() {
        cancelLock.lock()
        cancelled = true
        let ps = runningProcesses
        cancelLock.unlock()
        for p in ps where p.isRunning { p.terminate() }
    }

    var isCancelled: Bool {
        cancelLock.lock(); defer { cancelLock.unlock() }
        return cancelled
    }

    /// 用户主动取消（不按失败处理）
    struct Cancelled: LocalizedError {
        var errorDescription: String? { "已取消" }
    }

    /// 每个 Process 都过这一道：登记进表以便 cancel() 能杀掉，跑完再摘掉。
    private func track(_ p: Process) throws {
        cancelLock.lock()
        if cancelled { cancelLock.unlock(); throw Cancelled() }
        runningProcesses.append(p)
        cancelLock.unlock()
    }

    private func untrack(_ p: Process) {
        cancelLock.lock()
        runningProcesses.removeAll { $0 === p }
        cancelLock.unlock()
    }

    // MARK: ffmpeg 位置

    static var ffmpegURL: URL? {
        let fm = FileManager.default
        if let bundled = Bundle.main.url(forResource: "ffmpeg", withExtension: nil, subdirectory: "bin"),
           fm.isExecutableFile(atPath: bundled.path) {
            return bundled
        }
        let local = LockScreen.home.appendingPathComponent(".local/bin/ffmpeg")
        if fm.isExecutableFile(atPath: local.path) { return local }
        for p in ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"] where fm.isExecutableFile(atPath: p) {
            return URL(fileURLWithPath: p)
        }
        return nil
    }

    // MARK: PerfectLoop（SSIM 区域感知形变无缝循环）

    /// PerfectLoop 为「用户自选插件」：App 不内置，检测到用户自行安装的版本才启用。
    /// 以下占用数据为 2026-11-16 本机实测，写进 UI 推荐文案，让用户装之前就知道代价。
    /// - 磁盘：依赖环境（numpy/opencv/scipy/scikit-image/PIL）约 332 MB；核心源码仅 44 KB。
    /// - 内存：1280×720 转码峰值驻留集 353,304,576 B ≈ 337 MiB；分辨率越高越大。
    static let perfectLoopDiskFootprint = "约 330 MB 磁盘"
    static let perfectLoopMemoryFootprint = "约 340 MB 峰值内存"
    /// 导入入口的一句话推荐（装没装都会显示，让用户知道有这个可选插件）
    static let perfectLoopRecommendation =
        "推荐安装 PerfectLoop 插件，循环更顺滑（\(perfectLoopDiskFootprint) / \(perfectLoopMemoryFootprint)）"

    /// 插件安装包的「直接下载」链接（不是 releases 列表页）。
    /// 关键：用户点「下载」按钮后必须立即开始下载 zip，绝不能扔到 releases 列表页——
    /// 那页默认是 App 更新说明，安装包藏在需手动展开的 Assets 区，普通用户根本找不到（2026-11-18 实测踩坑）。
    /// 用 latest/download 直链会自动指向最新 release 的同名附件；只要每个 release 都带上该附件即可。
    /// 若日后改到官网下载页，只改这一处即可。
    static let perfectLoopInstallURL =
        "https://github.com/zhang-1-kael/dong/releases/latest/download/PerfectLoop-Plugin-Installer.zip"

    /// 下载候选源，按顺序尝试第一个成功的。
    /// 兜底固定到 v3.40：v3.44/v3.45 发版时漏传了插件包，latest 直链会 302 到 v3.45 后 404，
    /// 用户侧表现成「下载失败，请检查网络后重试」，实际是资产缺失。v3.40 的包确认完整。
    /// 等后续 release 重新带上资产后，第一个源会自动生效，兜底只是不会让它再彻底挂掉。
    static let perfectLoopInstallURLs: [String] = [
        perfectLoopInstallURL,
        "https://github.com/zhang-1-kael/dong/releases/download/v3.40/PerfectLoop-Plugin-Installer.zip",
    ]
    /// 一键安装说明：App 内自动完成，无需用户解压/右键/重启。
    static let perfectLoopInstallSteps =
        "点上面按钮自动安装（约 330 MB 磁盘 / 340 MB 峰值内存），装完立即生效，无需重启"
    /// 带操作指引的推荐文案：纯文本环境（拖拽浮层 / 系统文件面板）里告诉用户怎么装
    static let perfectLoopRecommendationWithLink =
        perfectLoopRecommendation + "\n在「画面微调」面板点『一键安装』，装完立即生效"

    /// PerfectLoop 运行时：找到一个「能跑通依赖」的 python3 + 运行器。
    /// 懒加载并缓存；找不到（用户没装插件，或装的 python 缺 numpy / opencv / scikit-image）则为 nil，
    /// 转码回退内置 blend / 普通硬切。
    /// 运行器顺序：先用户自行安装的插件目录（推荐路径），再兼容老版本 bundle 内的副本。
    private static var _perfectLoopRuntime: (python: URL, runner: URL)?
    static var perfectLoopRuntime: (python: URL, runner: URL)? {
        if let cached = _perfectLoopRuntime { return cached }
        let fm = FileManager.default
        let pluginDir = LockScreen.home.appendingPathComponent(".local/share/VideoWallpaper/perfectloop-plugin")
        let runnerCandidates: [URL?] = [
            pluginDir.appendingPathComponent("perfectloop_runner.py"),
            pluginDir.appendingPathComponent("tools/perfectloop_runner.py"),
            Bundle.main.url(forResource: "perfectloop_runner", withExtension: "py", subdirectory: "tools"),
            Bundle.main.url(forResource: "perfectloop_runner", withExtension: "py"),
            URL(fileURLWithPath: "tools/perfectloop_runner.py"),
        ]
        guard let runner = runnerCandidates.first(where: { $0 != nil && fm.isExecutableFile(atPath: $0!.path) }) else {
            _perfectLoopRuntime = nil
            return nil
        }
        let pyCandidates = [
            LockScreen.home.appendingPathComponent(".local/share/VideoWallpaper/perfectloop-venv/bin/python3"),
            LockScreen.home.appendingPathComponent(".local/bin/python3"),
            URL(fileURLWithPath: "/opt/homebrew/bin/python3"),
            URL(fileURLWithPath: "/usr/bin/python3"),
        ]
        for py in pyCandidates where fm.isExecutableFile(atPath: py.path) {
            let p = Process()
            p.executableURL = py
            p.arguments = [runner!.path, "--check"]
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = Pipe()
            p.standardError = Pipe()
            guard (try? p.run()) != nil else { continue }
            p.waitUntilExit()
            if p.terminationStatus == 0 {
                _perfectLoopRuntime = (python: py, runner: runner!)
                return _perfectLoopRuntime
            }
        }
        _perfectLoopRuntime = nil
        return nil
    }

    /// 运行时是否可用（存在能跑依赖的 python + 运行器）。
    static func perfectLoopAvailable() -> Bool { perfectLoopRuntime != nil }

    /// 插件装好后调用：清掉懒加载缓存，让下次转码重新发现新装的插件，无需重启 App。
    static func invalidatePerfectLoopRuntime() { _perfectLoopRuntime = nil }

    // MARK: 探测

    static func probe(_ url: URL) -> Info? {
        let asset = AVURLAsset(url: url)
        let dur = CMTimeGetSeconds(asset.duration)
        guard dur.isFinite, dur > 0.2 else { return nil }
        guard let track = asset.tracks(withMediaType: .video).first else { return nil }
        let size = track.naturalSize.applying(track.preferredTransform)
        let fps = Double(track.nominalFrameRate) > 0 ? Double(track.nominalFrameRate) : 30
        return Info(duration: dur,
                    fps: fps,
                    width: Int(abs(size.width).rounded()),
                    height: Int(abs(size.height).rounded()))
    }

    /// 目标尺寸：等比例缩进屏幕框内，保持原片比例（不再强改成屏幕比例，避免把上下/左右裁掉）
    static func targetSize(for info: Info) -> (w: Int, h: Int) {
        let screen = NSScreen.main?.frame.size ?? CGSize(width: 1600, height: 1000)
        let scale = max(NSScreen.main?.backingScaleFactor ?? 2, 1)
        // 屏幕的物理像素框（上限 3200×2000，省点体积）
        let boxW = min(3200.0, screen.width * scale)
        let boxH = min(2000.0, screen.height * scale)
        let sw = Double(max(info.width, 2))
        let sh = Double(max(info.height, 2))
        // 只缩不放，等比塞进框里
        let k = min(1.0, min(boxW / sw, boxH / sh))
        var w = Int((sw * k).rounded())
        var h = Int((sh * k).rounded())
        w -= w % 2
        h -= h % 2
        return (max(w, 2), max(h, 2))
    }

    // MARK: 片尾水印 / 片尾卡检测

    /// 上一次 importVideo 的处理结果（给界面提示用）
    private(set) var lastTrimmed: Double = 0        // 片尾
    private(set) var lastHeadTrimmed: Double = 0    // 片头
    private(set) var lastWatermark: Watermark?      // 画面内角标

    /// 找视频结尾那段"几乎不动"的片尾卡（作者名、logo、片尾水印），返回应该截到哪儿。
    /// 做法：每秒取 8 帧、算相邻帧差（运动量），结尾若有一大段运动量骤降就认定是片尾卡。
    func detectEndCard(url: URL, duration: Double) -> (end: Double, removed: Double)? {
        guard duration > 7 else { return nil }
        let window = min(30.0, max(6.0, duration * 0.6))
        let start = max(0.0, duration - window)

        let vf = "fps=8,scale=160:-2,tblend=all_mode=difference,"
            + "signalstats,metadata=print:key=lavfi.signalstats.YAVG:file=-"
        let r = run(["-nostdin", "-hide_banner", "-loglevel", "error",
                     "-ss", String(format: "%.3f", start), "-copyts",
                     "-i", url.path, "-an", "-vf", vf, "-f", "null", "-"])
        guard r.code == 0 else { return nil }

        let samples = Self.parseMotion(r.out, fallbackStart: start)
        guard samples.count > 24 else { return nil }

        // 前 60% 的窗口当作"正片"，用中位数当基准（壁纸很多本身就很静，所以要相对比较）
        let pivot = start + window * 0.6
        let content = samples.filter { $0.t < pivot }.map { $0.v }.sorted()
        guard content.count > 12 else { return nil }
        let baseline = content[content.count / 2]

        // 修复（2026-11-22 用户反馈「本地视频拖进来只截取了一部分」）：
        // 整段素材本身就很"安静"时（风景、夜景、雪景、缓慢渐变/延时），帧差中位数只有 0.2~0.5，
        // 根本不存在「正片 + 静止片尾卡」这种结构。旧逻辑的绝对下限 still=max(baseline*0.12, 0.25)
        // 比这些正常画面的帧差还高，于是把结尾一大段正常内容判成「静止片尾」裁掉，
        // 最长能裁走 40% 时长 —— 用户看到的就是「只截了一部分」。
        // 这里加一道保护：基准运动量太低就整体放弃检测，宁可留着也不误裁。
        guard baseline >= 1.0 else { return nil }

        func meanMotion(after t: Double) -> Double {
            // 不含切点自身那一帧（那一帧的帧差是两个场景的差，数值巨大）
            let tail = samples.filter { $0.t > t + 0.001 }.map { $0.v }
            guard !tail.isEmpty else { return 0 }
            return tail.reduce(0, +) / Double(tail.count)
        }

        // ── 信号 A：结尾有一次"硬切"，切完就没动静了 → 片尾卡 ──
        let spike = max(baseline * 4, 10.0)
        var cut: Double?
        for s in samples where s.t >= duration * 0.5 {
            if s.v >= spike { cut = s.t }        // 取符合条件的最后一个
        }
        if let c = cut {
            let removed = duration - c
            if removed >= 1.0, removed <= min(8.0, max(4.0, duration * 0.25)),
               meanMotion(after: c) <= max(baseline * 0.5, 1.5) {
                return (c, removed)
            }
        }

        // ── 信号 B：结尾一段几乎全静止（淡出到黑屏 / 静态 logo） ──
        // 阈值收紧：绝对下限从 0.25 降到 0.08，相对值 0.12→0.15，只认「真正定住」的画面。
        let still = max(baseline * 0.15, 0.08)
        var idx = samples.count - 1
        var quietStart: Double?
        while idx >= 0, samples[idx].v <= still {
            quietStart = samples[idx].t
            idx -= 1
        }
        if let qs = quietStart {
            let removed = duration - qs
            // 上限从 duration*0.4 收到 min(8s, duration*0.25)：片尾卡通常几秒，不该吞掉大段正片
            if removed >= 1.2, removed <= min(8.0, max(3.0, duration * 0.25)) {
                return (qs, removed)
            }
        }

        return nil
    }

    /// 跑一个 ffmpeg 子进程，把 stdout / stderr 都收回来
    private func run(_ args: [String]) -> (out: String, err: String, code: Int32) {
        let p = Process()
        p.executableURL = ffmpeg
        p.arguments = args
        p.standardInput = FileHandle.nullDevice
        let o = Pipe(), e = Pipe()
        p.standardOutput = o
        p.standardError = e

        var errData = Data()
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            errData = e.fileHandleForReading.readDataToEndOfFile()
            sem.signal()
        }
        do { try track(p) } catch { return ("", "cancelled", -1) }
        do { try p.run() } catch {
            untrack(p)
            return ("", error.localizedDescription, -1)
        }
        let outData = o.fileHandleForReading.readDataToEndOfFile()
        sem.wait()
        p.waitUntilExit()
        untrack(p)
        return (String(data: outData, encoding: .utf8) ?? "",
                String(data: errData, encoding: .utf8) ?? "",
                p.terminationStatus)
    }

    // MARK: 片头 / 角标

    /// 画面里常驻不动的一小块（平台角标、作者水印），坐标按最终输出尺寸算
    struct Watermark {
        var x: Int
        var y: Int
        var w: Int
        var h: Int
        var corner: String
    }

    /// 解析 ffmpeg 的 metadata=print 输出，拿到 (时间, 运动量)
    private static func parseMotion(_ text: String, fallbackStart: Double) -> [(t: Double, v: Double)] {
        var samples: [(t: Double, v: Double)] = []
        var t = fallbackStart
        for line in text.split(separator: "\n") {
            if line.hasPrefix("frame:") {
                if let rng = line.range(of: "pts_time:") {
                    let num = line[rng.upperBound...].prefix { "0123456789.-".contains($0) }
                    if let d = Double(num) { t = d }
                }
            } else if line.hasPrefix("lavfi.signalstats.YAVG=") {
                if let v = Double(line.dropFirst("lavfi.signalstats.YAVG=".count)), v.isFinite {
                    samples.append((t, v))
                }
            }
        }
        return samples
    }

    /// 整段扫一遍运动量（1/fps 秒一帧，数值 = 相邻帧平均亮度差）
    private func scanMotion(url: URL, from: Double, to: Double,
                            fps: Int, width: Int) -> [(t: Double, v: Double)] {
        let vf = "fps=\(fps),scale=\(width):-2,tblend=all_mode=difference,"
            + "signalstats,metadata=print:key=lavfi.signalstats.YAVG:file=-"
        let r = run(["-nostdin", "-hide_banner", "-loglevel", "error",
                     "-ss", String(format: "%.3f", from), "-copyts",
                     "-i", url.path, "-an",
                     "-t", String(format: "%.3f", max(to - from, 0.5)),
                     "-vf", vf, "-f", "null", "-"])
        guard r.code == 0 else { return [] }
        return Self.parseMotion(r.out, fallbackStart: from)
    }

    /// 片头介绍：开头那段运动明显比主体大，且有一次硬切或骤降进入主体 → 返回该剪到哪儿
    func detectHead(url: URL, duration: Double) -> Double? {
        guard duration > 8 else { return nil }
        let samples = scanMotion(url: url, from: 0, to: duration, fps: 6, width: 128)
        guard samples.count > 30 else { return nil }

        // 主体基准：后半段运动量的中位数（壁纸本身也可能在动，所以只做相对比较）
        let body = samples.filter { $0.t >= duration * 0.55 }.map { $0.v }.sorted()
        guard body.count > 10 else { return nil }
        let baseline = body[body.count / 2]

        let quiet = max(baseline * 1.25, 2.5)
        let loud = max(baseline * 2.5, 6.0)
        let limit = duration * 0.4

        var candidate: Double?

        // 信号 A：开头有一次硬切，切完就进入主体（介绍多半是多镜头剪辑）
        let spike = max(baseline * 4, 12.0)
        let cuts = samples.filter { $0.v >= spike && $0.t <= limit }.map { $0.t }
        candidate = nil
        if let last = cuts.last, last >= 1.2 {
            let before = samples.filter { $0.t < last }.map { $0.v }
            let after = samples.filter { $0.t > last + 0.35 && $0.t < last + 2.4 }.map { $0.v }
            if !before.isEmpty, !after.isEmpty {
                let bm = before.reduce(0, +) / Double(before.count)
                let am = after.reduce(0, +) / Double(after.count)
                if bm >= loud, am <= quiet,
                   cuts.count >= 2 || bm >= max(baseline * 3, 8),
                   duration - last >= 4.0 {
                    candidate = last
                }
            }
        }

        // 信号 B：没有硬切，但开头更"热闹"，之后突然安静下来
        if candidate == nil {
            for s in samples where s.t >= 1.2 && s.t <= limit {
                let before = samples.filter { $0.t < s.t }.map { $0.v }
                let after = samples.filter { $0.t >= s.t && $0.t < s.t + 1.6 }.map { $0.v }
                guard before.count > 8, after.count > 6 else { continue }
                let bm = before.reduce(0, +) / Double(before.count)
                let am = after.reduce(0, +) / Double(after.count)
                if bm >= loud, am <= quiet, duration - s.t >= 4.0 {
                    candidate = s.t
                    break
                }
            }
        }

        guard let c = candidate else { return nil }
        // 最后的把关：开头那一段得是「另一种画面」。
        // 很多壁纸开头本来就有推镜/淡入，运动量也大，但那还是同一张壁纸，不能剪。
        return headDiffersFromBody(url: url, cut: c, duration: duration) ? c : nil
    }

    /// 开头段落和主体段落是不是两种画面（黑底标题卡 / 口播 vs 正片）。
    /// 用 16 档灰度直方图的 L1 距离判断，同一张壁纸的前后差异会很小。
    private func headDiffersFromBody(url: URL, cut: Double, duration: Double) -> Bool {
        guard cut > 0.8, duration - cut > 2.5 else { return false }

        func hist(at t: Double) -> [Float]? {
            let r = runData(["-nostdin", "-hide_banner", "-loglevel", "error",
                             "-ss", String(format: "%.3f", t),
                             "-i", url.path, "-frames:v", "1",
                             "-vf", "scale=160:-2,format=gray", "-f", "rawvideo", "-"])
            guard r.code == 0, r.data.count > 800 else { return nil }
            var bins = [Float](repeating: 0, count: 16)
            for b in r.data { bins[Int(b) / 16] += 1 }
            let total = Float(r.data.count)
            return bins.map { $0 / total }
        }

        var heads: [[Float]] = []
        var bodies: [[Float]] = []
        for k in 1...3 {
            if let h = hist(at: cut * Double(k) / 4) { heads.append(h) }
            if let b = hist(at: cut + 1.5 + (duration - cut - 2) * Double(k) / 4) { bodies.append(b) }
        }
        guard !heads.isEmpty, !bodies.isEmpty else { return false }

        var sum: Float = 0
        var pairs = 0
        for h in heads {
            for b in bodies {
                var d: Float = 0
                for i in 0..<16 { d += abs(h[i] - b[i]) }
                sum += d / 2
                pairs += 1
            }
        }
        return sum / Float(max(pairs, 1)) >= 0.34
    }

    /// 画面内角标：找四角里「一段时间内始终是纯白、且有文字笔画」的小条块。
    /// 依据：平台水印是叠上去的白字（三通道都亮、几乎无色偏），而且位置不动。
    /// 画面里的白色高光虽然也白，但要么成片、要么没有密集笔画，会被形状与边缘密度筛掉。
    func detectWatermark(url: URL, from start: Double, to end: Double,
                         target: (w: Int, h: Int)) -> Watermark? {
        let span = end - start
        guard span > 2.0, target.w > 0, target.h > 0 else { return nil }

        let W = 480
        var ph = Int((Double(W) * Double(target.h) / Double(target.w)).rounded())
        if ph % 2 != 0 { ph += 1 }
        ph = max(ph, 64)
        // 按成片的裁切方式缩到小图，检测到的框可以直接映射回成片坐标
        let vf = "scale=\(W):\(ph):flags=area:force_original_aspect_ratio=increase,crop=\(W):\(ph)"

        let wanted = 9
        let need = W * ph * 3
        var frames: [[UInt8]] = []
        for i in 0..<wanted {
            let t = start + span * (Double(i) + 0.5) / Double(wanted)
            let r = runData(["-nostdin", "-hide_banner", "-loglevel", "error",
                             "-ss", String(format: "%.3f", t),
                             "-i", url.path, "-frames:v", "1",
                             "-vf", vf, "-f", "rawvideo", "-pix_fmt", "rgb24", "-"])
            guard r.code == 0, r.data.count >= need else { continue }
            frames.append(Array(r.data.prefix(need)))
        }
        guard frames.count >= 5 else { return nil }

        let fc = Float(frames.count)
        let n = W * ph
        var sumGray = [Float](repeating: 0, count: n)
        var whiteHits = [Float](repeating: 0, count: n)

        for img in frames {
            for i in 0..<n {
                let r = Float(img[i * 3])
                let g = Float(img[i * 3 + 1])
                let b = Float(img[i * 3 + 2])
                sumGray[i] += (r + g + b) / 3
                let mn = min(r, min(g, b))
                let mx = max(r, max(g, b))
                if mn > 185 && mx - mn < 22 { whiteHits[i] += 1 }
            }
        }

        var gray = [Float](repeating: 0, count: n)
        for i in 0..<n { gray[i] = sumGray[i] / fc }

        var mask = [Bool](repeating: false, count: n)
        var grad = [Float](repeating: 0, count: n)
        for y in 1..<(ph - 1) {
            let row = y * W
            for x in 1..<(W - 1) {
                let i = row + x
                let g = abs(gray[i + 1] - gray[i - 1]) + abs(gray[i + W] - gray[i - W])
                grad[i] = g
                if g > 22 && whiteHits[i] / fc > 0.72 { mask[i] = true }
            }
        }

        let regions: [(String, Int, Int, Int, Int)] = [
            ("左上角", 0, 0, Int(Double(W) * 0.45), Int(Double(ph) * 0.27)),
            ("右上角", Int(Double(W) * 0.55), 0, W, Int(Double(ph) * 0.27)),
            ("左下角", 0, Int(Double(ph) * 0.73), Int(Double(W) * 0.45), ph),
            ("右下角", Int(Double(W) * 0.55), Int(Double(ph) * 0.73), W, ph),
        ]

        var best: (corner: String, x0: Int, y0: Int, x1: Int, y1: Int, score: Int)?
        let maxArea = Double(W * ph) * 0.045

        for (name, rx0, ry0, rx1, ry1) in regions {
            let rowTh = max(3, Int(Double(rx1 - rx0) * 0.02))
            func rowHits(_ y: Int) -> Int {
                var c = 0
                let base = y * W
                for x in rx0..<rx1 where mask[base + x] { c += 1 }
                return c
            }

            var y = max(ry0, 1)
            while y < min(ry1, ph - 1) {
                guard rowHits(y) > rowTh else { y += 1; continue }
                var ya = y, yb = y, gap = 0
                while y < min(ry1, ph - 1), gap <= 1 {
                    if rowHits(y) > rowTh { yb = y; gap = 0 } else { gap += 1 }
                    y += 1
                }
                // 这一条横带里的左右边界
                var minX = Int.max, maxX = -1, area = 0
                for yy in ya...yb {
                    let base = yy * W
                    for x in rx0..<rx1 where mask[base + x] {
                        area += 1
                        if x < minX { minX = x }
                        if x > maxX { maxX = x }
                    }
                }
                guard maxX >= minX, area > 0 else { continue }
                let bw = maxX - minX + 1
                let bh = yb - ya + 1
                guard bw >= 26, bh >= 6 else { continue }
                guard Double(bw) <= Double(W) * 0.38, Double(bh) <= Double(ph) * 0.20 else { continue }
                guard Double(bw * bh) <= maxArea else { continue }
                guard Double(bh) <= Double(ph) * 0.065 else { continue }

                // 水印是细长的字行；成片的白色高光宽高比小、内部也没那么多笔画
                let aspect = Double(bw) / Double(bh)
                guard aspect >= 4.2 else { continue }
                var edges = 0
                for yy in ya...yb {
                    let base = yy * W
                    for x in minX...maxX where grad[base + x] > 22 { edges += 1 }
                }
                let dens = Double(edges) / Double(bw * bh)
                guard dens >= 0.55 else { continue }
                guard Double(area) / Double(bw * bh) >= 0.08 else { continue }

                // 水印一定贴着画面边角；画面自带的 UI / 白色图案通常离边远
                let gapX = min(minX - rx0 + (rx0 == 0 ? 0 : 0), W - 1 - maxX)
                let gapY = min(ya, ph - 1 - yb)
                guard Double(gapX) <= Double(W) * 0.06 else { continue }
                guard Double(gapY) <= Double(ph) * 0.12 else { continue }

                let score = bw * bh
                if best == nil || score > best!.score {
                    best = (name, minX, ya, maxX, yb, score)
                }
            }
        }
        guard let b = best else { return nil }

        // 外扩一点，把抗锯齿边缘和阴影一起盖住
        let pad = 6
        let sx = Double(target.w) / Double(W)
        let sy = Double(target.h) / Double(ph)
        var x = Int((Double(b.x0 - pad) * sx).rounded(.down))
        var y = Int((Double(b.y0 - pad) * sy).rounded(.down))
        var w = Int((Double(b.x1 - b.x0 + 1 + pad * 2) * sx).rounded(.up))
        var h = Int((Double(b.y1 - b.y0 + 1 + pad * 2) * sy).rounded(.up))

        x = max(0, min(x, target.w - 4))
        y = max(0, min(y, target.h - 4))
        w = min(w, target.w - x)
        h = min(h, target.h - y)
        if x % 2 != 0 { x -= 1 }
        if y % 2 != 0 { y -= 1 }
        if w % 2 != 0 { w -= 1 }
        if h % 2 != 0 { h -= 1 }
        guard w >= 12, h >= 10 else { return nil }

        return Watermark(x: x, y: y, w: w, h: h, corner: b.corner)
    }

    /// 读二进制输出（抽帧灰度图用）
    private func runData(_ args: [String]) -> (data: Data, code: Int32) {
        let p = Process()
        p.executableURL = ffmpeg
        p.arguments = args
        p.standardInput = FileHandle.nullDevice
        let o = Pipe(), e = Pipe()
        p.standardOutput = o
        p.standardError = e
        DispatchQueue.global().async { _ = e.fileHandleForReading.readDataToEndOfFile() }
        do { try track(p) } catch { return (Data(), -1) }
        do { try p.run() } catch { untrack(p); return (Data(), -1) }
        let d = o.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        untrack(p)
        // 被取消：返回 -1 让上层当成「探测失败」自然收摊（不要报错弹窗）
        return (d, isCancelled ? -1 : p.terminationStatus)
    }

    // MARK: 转码

    func transcode(input: URL, output: URL, info: Info, size: (w: Int, h: Int),
                   start: Double = 0, end: Double? = nil,
                   watermark: Watermark? = nil) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)

        // 片头介绍 / 片尾卡被切掉后，一切时长都按剩下的算
        var s = min(max(start, 0), max(info.duration - 1.0, 0))
        var e = min(max(end ?? info.duration, s + 0.6), info.duration)
        // 素材首尾的黑帧垫片自动掐掉：不掐的话循环一圈就黑闪一下（详见方法注释）
        (s, e) = Self.trimBlackPadding(ffmpeg: ffmpeg, input: input, s: s, e: e)
        let dur = max(e - s, 0.6)
        // 帧率 / 淡化来自「画面微调」的生成设置；默认跟随源、上限 30、淡化 0（无缝循环）
        let cfr = Tuning.effectiveFPS(source: info.fps)
        let fade = dur > 2.0 ? min(Tuning.fadeSeconds, dur * 0.4) : 0.0
        let cut = max(dur - fade, 0.2)
        // 尺寸已经按原片比例算好，这里只做等比缩放，不再裁切（以前会把两侧/上下裁掉，画面看着被放大）
        let base = "fps=\(cfr),scale=\(size.w):\(size.h):flags=lanczos,"
            + "unsharp=5:5:0.4:5:5:0,format=yuv420p"

        func f(_ v: Double) -> String { String(format: "%.3f", v) }

        var args = ["-y", "-nostdin", "-hide_banner", "-loglevel", "error",
                    "-progress", "pipe:1", "-nostats"]

        // 每路输入都要走的同一条链：统一帧率 → 裁到目标尺寸 → 锐化 → 糊掉角标 → 统一像素格式
        var pipe = base
        if let wm = watermark {
            // delogo 用四周像素插值把这块填掉，比「打一块模糊」自然得多，不会留下一个灰方块
            let dx = max(1, min(wm.x, size.w - wm.w - 2))
            let dy = max(1, min(wm.y, size.h - wm.h - 2))
            pipe += ",delogo=x=\(dx):y=\(dy):w=\(wm.w):h=\(wm.h)"
        }
        pipe += ",setsar=1"

        // PerfectLoop：用「SSIM 区域感知形变」消除循环接缝 —— 只对首尾不同的区域做加权形变，
        // 相似区域直接淡入首帧，比整段线性溶解自然得多。任一环节失败都回退到原来的流程。
        //
        // 触发条件（2026-11-16 放宽）：
        //  - fade>0：本来就要做首尾过渡，用形变代替 blend（原有行为）。
        //  - fade==0 且 autoSeamless（默认开）：抖音等短视频首尾画面不相连，硬切每圈跳一下，
        //    也用形变补一段过渡，省得用户手动去开「首尾淡化」。
        // 两条路径都要求运行时（python + 依赖 + 运行器）齐全，否则回退。
        let wantSeamless = fade > 0 || Tuning.autoSeamless
        if Tuning.usePerfectLoop, wantSeamless,
           let rt = Self.perfectLoopRuntime {
            do {
                onStage?("优化中（\(size.w)×\(size.h)，\(cfr) fps，PerfectLoop 无缝循环）…")
                try runPerfectLoop(input: input, output: output,
                                   start: s, duration: dur, size: size, cfr: cfr,
                                   watermark: watermark, fade: fade,
                                   python: rt.python, runner: rt.runner)
                return
            } catch {
                onStage?(fade > 0 ? "PerfectLoop 不可用，回退到内置交叉淡化…"
                                  : "PerfectLoop 不可用，保持普通循环…")
                // 继续往下走 ffmpeg 流程（fade>0 走 blend，fade==0 走硬切）
            }
        }

        if fade > 0 {
            // 首尾淡化分三段、各自独立 seek 取：片尾 fade、片头 fade、中间主体。
            //
            // 以前是在同一个输入上 split 再 trim 到片尾，问题在于 concat 会先等首段（来自片尾），
            // 等于要求 ffmpeg 把整片逐帧缓存下来等最后几秒 —— 内存随长度线性涨（约 130MB/分钟），
            // 20 分钟的片子飙到 2.6GB 就被系统 SIGKILL，界面报「处理失败」。
            // 现在三段分别 seek，只缓存 0.4 秒，20 分钟片子峰值内存约 170MB。
            args += ["-ss", f(s + dur - fade), "-t", f(fade), "-i", input.path,
                     "-ss", f(s),               "-t", f(fade), "-i", input.path,
                     "-ss", f(s + fade),        "-t", f(dur - fade), "-i", input.path]
            let graph = "[0:v]setpts=PTS-STARTPTS,\(pipe)[a];"
                + "[1:v]setpts=PTS-STARTPTS,\(pipe)[b];"
                + "[a][b]blend=all_expr='A*(1-T/\(f(fade)))+B*(T/\(f(fade)))':shortest=1[mix];"
                + "[2:v]setpts=PTS-STARTPTS,\(pipe)[mid];"
                + "[mix][mid]concat=n=2:v=1:a=0[out]"
            args += ["-filter_complex", graph, "-map", "[out]"]
        } else {
            args += ["-ss", f(s), "-t", f(dur), "-i", input.path]
            args += ["-filter_complex", "[0:v]setpts=PTS-STARTPTS,\(pipe)[out]", "-map", "[out]"]
        }

        args += ["-an", "-c:v", "libx264", "-profile:v", "high", "-pix_fmt", "yuv420p",
                 // 画质档位：CRF 18（恒定质量，接近透明）。
                 // 2026-11-16：maxrate 从 20M 放宽到 80M。壁纸是本地循环播放的短片，
                 // 体积不是瓶颈；但 4K 源缩到 2408×1354 / 60fps 后复杂度高，
                 // 20M 的硬上限会把 CRF 18 想要的码率卡死，暗部和运动细节照样糊。
                 // 放宽后 CRF 才能真正发挥作用；bufsize 按 maxrate×2 配。
                 "-crf", "18", "-preset", "medium",
                 "-maxrate", "80M", "-bufsize", "160M",
                 "-r", "\(cfr)", "-g", "\(cfr * 2)",
                 "-movflags", "+faststart", output.path]

        try? fm.removeItem(at: output)

        let p = Process()
        p.executableURL = ffmpeg
        p.arguments = args
        // 后台进程若还连着终端，ffmpeg 读 stdin 会被 SIGTTIN 挂住，永远跑不完
        p.standardInput = FileHandle.nullDevice
        let out = Pipe()
        p.standardOutput = out
        let errPipe = Pipe()
        p.standardError = errPipe
        // stderr 必须有人读，否则缓冲区满了一样会卡住；顺便留个尾巴用于报错
        let errLock = NSLock()
        var errTail = Data()
        errPipe.fileHandleForReading.readabilityHandler = { fh in
            let chunk = fh.availableData
            guard !chunk.isEmpty else { return }
            errLock.lock()
            errTail.append(chunk)
            if errTail.count > 4096 { errTail = errTail.suffix(4096) }
            errLock.unlock()
        }

        let total = max(cut, 0.1)
        var buffer = Data()
        out.fileHandleForReading.readabilityHandler = { fh in
            let chunk = fh.availableData
            guard !chunk.isEmpty else { return }
            buffer.append(chunk)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[..<nl]
                buffer.removeSubrange(...nl)
                guard let s = String(data: line, encoding: .utf8) else { continue }
                if s.hasPrefix("out_time_us="), let us = Double(s.dropFirst(12)) {
                    let pct = min(1.0, max(0.0, us / 1_000_000.0 / total))
                    self.callbackQueue.async { self.onProgress?(pct) }
                }
            }
        }

        try track(p)
        try p.run()
        p.waitUntilExit()
        untrack(p)
        out.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil
        // 被用户取消：删掉半成品，抛专用错误，不当作 ffmpeg 失败
        if isCancelled {
            try? fm.removeItem(at: output)
            throw Cancelled()
        }

        if p.terminationStatus != 0 {
            try? fm.removeItem(at: output)
            errLock.lock()
            let detail = String(data: errTail, encoding: .utf8)?
                .split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .suffix(1)
                .joined() ?? ""
            errLock.unlock()
            let code = Int(p.terminationStatus)
            let reason: String
            if code > 128 {
                // 被信号终止：ffmpeg 不会往 stderr 写任何东西，只能说清是哪种中断
                reason = "处理被系统中断了（通常是内存不够）。太长或太清晰的片子，"
                    + "先用剪辑工具剪到 10 分钟以内再导入"
            } else if detail.isEmpty {
                reason = "视频处理失败（源文件可能不受支持）"
            } else {
                reason = "视频处理失败：\(detail)"
            }
            throw NSError(domain: "Transcoder", code: code,
                          userInfo: [NSLocalizedDescriptionKey: reason])
        }
    }

    // MARK: PerfectLoop 子进程

    /// 调 perfectloop_runner.py：对 [start, start+duration] 这段主体做 SSIM 形变无缝循环，
    /// 输出 h264 mp4（参数与内置转码一致）。从 stdout 解析 `progress=` 刷新进度条。
    private func runPerfectLoop(input: URL, output: URL, start: Double, duration: Double,
                               size: (w: Int, h: Int), cfr: Int, watermark: Watermark?,
                               fade: Double, python: URL, runner: URL) throws {
        // fade>0 时形变帧数跟着淡化秒数走；fade==0（自动无缝）时给一段默认 0.35 秒的过渡，
        // 太短（比如 4 帧）过渡会很生硬，反而像跳帧。
        let morphSteps = fade > 0 ? max(4, Int((fade * Double(cfr)).rounded()))
                                  : max(8, Int((0.35 * Double(cfr)).rounded()))
        var args: [String] = [
            runner.path, input.path, output.path,
            "--width", "\(size.w)", "--height", "\(size.h)",
            "--fps", "\(cfr)", "--crf", "18",
            "--start", String(format: "%.3f", start),
            "--duration", String(format: "%.3f", duration),
            "--morph_steps", "\(morphSteps)",
            "--ffmpeg", ffmpeg.path,
        ]
        if let wm = watermark {
            let dx = max(1, min(wm.x, size.w - wm.w - 2))
            let dy = max(1, min(wm.y, size.h - wm.h - 2))
            args += ["--delogo", "\(dx):\(dy):\(wm.w):\(wm.h)"]
        }

        try? FileManager.default.removeItem(at: output)

        let p = Process()
        p.executableURL = python
        p.arguments = args
        p.standardInput = FileHandle.nullDevice
        let out = Pipe()
        p.standardOutput = out
        let errPipe = Pipe()
        p.standardError = errPipe
        let errLock = NSLock()
        var errTail = Data()
        errPipe.fileHandleForReading.readabilityHandler = { fh in
            let chunk = fh.availableData
            guard !chunk.isEmpty else { return }
            errLock.lock()
            errTail.append(chunk)
            if errTail.count > 4096 { errTail = errTail.suffix(4096) }
            errLock.unlock()
        }

        var buffer = Data()
        out.fileHandleForReading.readabilityHandler = { fh in
            let chunk = fh.availableData
            guard !chunk.isEmpty else { return }
            buffer.append(chunk)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[..<nl]
                buffer.removeSubrange(...nl)
                guard let s = String(data: line, encoding: .utf8) else { continue }
                if s.hasPrefix("progress="), let v = Double(s.dropFirst(9)) {
                    self.callbackQueue.async { self.onProgress?(min(1.0, max(0.0, v))) }
                }
            }
        }

        try track(p)
        try p.run()
        p.waitUntilExit()
        untrack(p)
        out.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil
        // 被用户取消：删掉半成品，抛专用错误，不当作 ffmpeg 失败
        if isCancelled {
            try? FileManager.default.removeItem(at: output)
            throw Cancelled()
        }

        if p.terminationStatus != 0 {
            try? FileManager.default.removeItem(at: output)
            errLock.lock()
            let detail = String(data: errTail, encoding: .utf8)?
                .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }.suffix(1).joined() ?? ""
            errLock.unlock()
            throw NSError(domain: "Transcoder", code: Int(p.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey:
                            "PerfectLoop 处理失败" + (detail.isEmpty ? "" : "：\(detail)")])
        }
    }

    /// 一步到位：优化并放进壁纸库，返回新文件
    // MARK: 图片 → 静态壁纸

    /// 图片不硬做成「会动的视频」：先归一成一张不透明 PNG，再编码成 2 秒 30fps 的
    /// 静帧 mp4。播放器循环到的永远是同一帧，画面完全静止；但缩略图、卡片、切换、
    /// 轮播、锁屏跟随这些既有链路依旧全部照常工作，播放层一行都不用改。
    /// 刻意不走 importVideo：片头片尾检测、掐黑场、首尾淡化都是给视频用的，
    /// 拿去处理一张纯色图只会帮倒忙。
    func importStillImage(source: URL, into libraryDir: URL) throws -> URL {
        onStage?("读取图片…")
        let flat = try Self.flattenImage(source)
        defer { try? FileManager.default.removeItem(at: flat.url) }

        let size = Self.targetSize(for: Info(duration: 2, fps: 30,
                                             width: flat.width, height: flat.height))
        var name = source.deletingPathExtension().lastPathComponent
        name = name.replacingOccurrences(of: "/", with: "-")
            .trimmingCharacters(in: .whitespaces)
        if name.isEmpty { name = "壁纸" }
        var dest = libraryDir.appendingPathComponent(name + ".mp4")
        var n = 2
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = libraryDir.appendingPathComponent("\(name) \(n).mp4")
            n += 1
        }

        onStage?("做成静态壁纸…")
        let r = run([
            "-y", "-hide_banner", "-loglevel", "error", "-nostdin",
            "-loop", "1", "-framerate", "30", "-i", flat.url.path,
            "-t", "2",
            "-vf", "scale=\(size.w):\(size.h):flags=lanczos,format=yuv420p",
            "-an", "-c:v", "libx264", "-profile:v", "high", "-pix_fmt", "yuv420p",
            "-crf", "18", "-preset", "medium", "-r", "30",
            "-movflags", "+faststart", dest.path,
        ])
        guard r.code == 0, FileManager.default.fileExists(atPath: dest.path) else {
            try? FileManager.default.removeItem(at: dest)
            let why = String(r.err.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))
            throw NSError(domain: "Transcoder", code: 3,
                          userInfo: [NSLocalizedDescriptionKey:
                            "这张图片没能做成壁纸" + (why.isEmpty ? "" : "：\(why)")])
        }
        onStage?("生成缩略图…")
        _ = Thumbs.image(for: dest)
        return dest
    }

    /// ImageIO 解码任意图片 → 一张不透明的临时 PNG。
    /// - CreateThumbnailAtIndex + WithTransform 让 HEIC / 手机照片的 EXIF 方向自动摆正；
    /// - 画到黑底上抹掉 alpha：透明 PNG 直接进 H.264，透明区域会花屏；
    /// - 统一成 PNG 后 ffmpeg 不用自带 heif / webp 解码器也能处理。
    private static func flattenImage(_ url: URL) throws -> (url: URL, width: Int, height: Int) {
        let fail = NSError(domain: "Transcoder", code: 4,
                           userInfo: [NSLocalizedDescriptionKey:
                            "读不出这张图片，可能格式不支持或文件损坏"])
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw fail }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 8000,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(src, 0, nil) else { throw fail }
        let w = cg.width, h = cg.height
        guard w > 0, h > 0 else { throw fail }
        guard let ctx = CGContext(data: nil, width: w, height: h,
                                  bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw fail }
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let flat = ctx.makeImage() else { throw fail }

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("vw-still-\(UUID().uuidString).png")
        guard let dst = CGImageDestinationCreateWithURL(tmp as CFURL,
                                                        "public.png" as CFString, 1, nil)
        else { throw fail }
        CGImageDestinationAddImage(dst, flat, nil)
        guard CGImageDestinationFinalize(dst) else {
            try? FileManager.default.removeItem(at: tmp)
            throw fail
        }
        return (tmp, w, h)
    }

    /// - Parameter autoTrimIntroOutro: 是否自动检测并裁掉「片头介绍 / 片尾卡」。
    ///   用户自己拖进来的本地视频一律为 false —— 他的片头片尾就是内容的一部分，
    ///   算法没法区分「正常的开场/静止收尾」和「作者的片头介绍/片尾卡」，误裁就是「只截了一部分」。
    ///   网络下载的素材（常带作者片头/水印/片尾卡）保持 true。
    func importVideo(source: URL, into libraryDir: URL, autoTrimIntroOutro: Bool = true) throws -> URL {
        guard let info = Self.probe(source) else {
            throw NSError(domain: "Transcoder", code: 2,
                          userInfo: [NSLocalizedDescriptionKey:
                            "读不出这个视频的信息。只认 mp4 / mov / m4v 三种外壳，"
                            + "文件也可能是坏的、没下载完，或者还在 iCloud 里没落到本地"])
        }
        onStage?("读取视频信息…")
        let size = Self.targetSize(for: info)

        var name = source.deletingPathExtension().lastPathComponent
        name = name.replacingOccurrences(of: "/", with: "-").trimmingCharacters(in: .whitespaces)
        if name.isEmpty { name = "壁纸" }
        var dest = libraryDir.appendingPathComponent(name + ".mp4")
        var n = 2
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = libraryDir.appendingPathComponent("\(name) \(n).mp4")
            n += 1
        }

        let fps = Tuning.effectiveFPS(source: info.fps)

        // 片头介绍 / 片尾卡 / 画面角标：先都判一遍，再把中间的主体送去转码
        lastTrimmed = 0
        lastHeadTrimmed = 0
        lastWatermark = nil

        var tail = info.duration
        onStage?("检查片头片尾…")
        if autoTrimIntroOutro, let trim = detectEndCard(url: source, duration: info.duration) {
            tail = trim.end
            lastTrimmed = trim.removed
        }
        var head = 0.0
        // 片头检测同样只在「网络素材」时启用；本地导入保持原样（用户反馈过被裁掉开头 7 秒）
        if autoTrimIntroOutro, let h = detectHead(url: source, duration: tail) {
            head = h
            lastHeadTrimmed = h
        }
        // 两头都剪完至少要剩 3 秒，不然宁可留着片头
        if tail - head < 3.0 {
            head = 0
            lastHeadTrimmed = 0
        }
        // 「最长片段」：自动裁头尾之后再做一次上限截断
        if Tuning.maxDuration > 0, tail - head > Tuning.maxDuration {
            tail = head + Tuning.maxDuration
        }
        var notes: [String] = []
        if lastHeadTrimmed > 0 { notes.append(String(format: "片头 %.1f 秒", lastHeadTrimmed)) }
        if lastTrimmed > 0 { notes.append(String(format: "片尾 %.1f 秒", lastTrimmed)) }
        if !notes.isEmpty {
            onStage?("已裁掉" + notes.joined(separator: "、") + "，只留主体")
        }

        onStage?("检查画面里的角标…")
        if let wm = detectWatermark(url: source, from: head, to: tail, target: size) {
            lastWatermark = wm
            onStage?("已抹掉\(wm.corner)的角标")
        }

        onStage?("优化中（\(size.w)×\(size.h)，\(fps) fps，去跳帧 + 首尾淡化）…")
        // 先写到临时文件，成功后再移进库里。
        // 直接写 dest 的话，转码过程中库里躺着一个半成品（几十上百 MB），
        // 素材扫描会把它当成正式素材收进去 —— 用户看到一张黑屏/播不动的壁纸，
        // 转码失败时还会永久留下一堆坏文件。改完这里库里只会有完整成品。
        let staging = libraryDir.deletingLastPathComponent()
            .appendingPathComponent(".vw-staging-\(UUID().uuidString).mp4")
        do {
            try transcode(input: source, output: staging, info: info, size: size,
                          start: head, end: tail, watermark: lastWatermark)
            // 目标名可能已经被别的任务占了（并发导入）—— 重新找一个空位
            var final = dest
            var n = 2
            while FileManager.default.fileExists(atPath: final.path) {
                final = libraryDir.appendingPathComponent("\(name) \(n).mp4")
                n += 1
            }
            try FileManager.default.moveItem(at: staging, to: final)
            dest = final
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
        onStage?("生成缩略图…")
        _ = Thumbs.image(for: dest)
        return dest
    }

    // MARK: 首尾黑帧垫片

    /// 自动掐掉素材首尾的黑帧垫片。
    ///
    /// 网上下载的壁纸素材经常首尾各带两三帧黑帧（上段淡出的残留、编码器对齐补齐），
    /// 每一帧单看都"没毛病"，一循环就每隔一圈黑闪一下——用户只会觉得壁纸有 bug。
    /// 这里只掐 ≤0.5 秒、贴着首尾的黑场；更长的黑场是内容（转场、刻意留黑），不动，
    /// 留给用户手动裁。检测只扫首尾各 1.5 秒的小窗口，长视频也几乎不增加耗时。
    private static func trimBlackPadding(ffmpeg: URL, input: URL, s: Double, e: Double) -> (Double, Double) {
        guard e - s > 1.6 else { return (s, e) }
        let window = 1.5

        func probe(_ args: [String]) -> [(Double, Double, Double)] {
            let p = Process()
            p.executableURL = ffmpeg
            p.arguments = args
            let errPipe = Pipe()
            p.standardOutput = Pipe()
            p.standardError = errPipe
            p.standardInput = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return [] }
            let data = errPipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard p.terminationStatus == 0,
                  let text = String(data: data, encoding: .utf8) else { return [] }
            var spans: [(Double, Double, Double)] = []
            for line in text.split(separator: "\n") where line.contains("black_start:") {
                guard let r = line.range(of: "black_start:") else { continue }
                let fields = line[r.lowerBound...].split(separator: " ")
                let vals = fields.compactMap { Double($0.split(separator: ":").last ?? Substring()) }
                if vals.count >= 3 { spans.append((vals[0], vals[1], vals[2])) }
            }
            return spans
        }

        func secs(_ v: Double) -> String { String(format: "%.3f", v) }
        let vf = "blackdetect=d=0.02:pix_th=0.12"

        var head = s
        var tail = e

        // 片头：黑场从窗口开头开始、且不长 → 起点推到黑场结束处（第一帧亮画面）。
        // 注意切点是 black_end（黑场的终点），不是"起点 + 黑场时长"——后者会差出一帧。
        for (st, en, du) in probe(["-hide_banner", "-loglevel", "info", "-nostdin",
                                   "-ss", secs(s), "-t", secs(window), "-i", input.path,
                                   "-vf", vf, "-an", "-f", "null", "-"]) {
            if st <= 0.02, du <= 0.5 { head = s + en }
        }
        // 片尾：黑场贴着窗口末端（black_end 到头）→ 终点收到黑场开始处（最后一帧亮画面）。
        // 容差 0.08：容器标称时长常比最后一帧的 pts 多出几十毫秒，卡太死会漏检。
        let windowStart = max(0, e - window)
        let windowEnd = min(window, e - head)
        for (st, en, du) in probe(["-hide_banner", "-loglevel", "info", "-nostdin",
                                   "-ss", secs(windowStart), "-t", secs(window), "-i", input.path,
                                   "-vf", vf, "-an", "-f", "null", "-"]) {
            if en >= windowEnd - 0.08, du <= 0.5 { tail = windowStart + st }
        }

        // 掐完至少还得留 0.6 秒画面，否则维持原样
        if tail - head >= 0.6, tail > e - 0.51 || head > s + 0.01 {
            return (head, tail)
        }
        return (s, e)
    }
}
