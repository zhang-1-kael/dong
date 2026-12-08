import Foundation
import AVFoundation

/// 画面微调设置。
///
/// 分两层，别混在一起：
/// - 实时层（speed / loopStart / loopLength / brightness）：改完广播 `changed`，
///   AppDelegate 直接改正在播的 player 或桌面叠层，不需要重新转码。
/// - 生成层（outputFPS / fadeSeconds / maxDuration）：写进视频文件的参数，
///   只有下次导入、或点「重新生成这张壁纸」才生效。
///
/// 存取方式跟 `LibraryBackdrop` 一致：UserDefaults + 通知，不引第三方依赖。
enum Tuning {

    enum Key {
        static let speed = "speed"
        static let loopStart = "loopStart"
        static let loopLength = "loopLength"
        static let brightness = "brightness"
        static let outputFPS = "outputFPS"
        static let fade = "fade"
        static let maxDuration = "maxDuration"
        /// 是否用 PerfectLoop（SSIM 形变）代替内置 blend 交叉淡化做无缝循环
        static let usePerfectLoop = "usePerfectLoop"
        /// 首尾淡化关闭（fade=0）时，是否仍自动用 PerfectLoop 消除循环跳变。
        /// 抖音等短视频首尾本来就接不上，硬切会每圈跳一下；开这个就不用手动去调淡化。
        static let autoSeamless = "autoSeamless"
        /// 前台应用全屏铺满某块屏时自动暂停壁纸（省电 / 不抢游戏资源）
        static let pauseOnFullscreen = "pauseOnFullscreen"
        /// 锁屏 / 息屏时自动暂停壁纸
        static let pauseOnLock = "pauseOnLock"
        /// 低电量模式时自动暂停壁纸（注意不是「用电池就停」）
        static let pauseOnLowBattery = "pauseOnLowBattery"
        /// 网页壁纸帧率上限：shadertoy 这类 WebGL 页面满帧跑会把 GPU 拉爆
        static let webFrameCap = "webFrameCap"
    }

    static let changed = Notification.Name("VWTuningChanged")
    static let regenerateRequested = Notification.Name("VWTuningRegenerateRequested")

    private static let prefix = "VWTuning."

    private static func read(_ key: String, _ fallback: Double) -> Double {
        let ud = UserDefaults.standard
        guard ud.object(forKey: prefix + key) != nil else { return fallback }
        return ud.double(forKey: prefix + key)
    }

    private static func write(_ key: String, _ value: Double) {
        UserDefaults.standard.set(value, forKey: prefix + key)
        NotificationCenter.default.post(name: changed, object: nil, userInfo: ["key": key])
    }

    // MARK: - 按壁纸存储

    /// 当前正在调的这张壁纸。由 AppDelegate 在切壁纸时写入，
    /// 微调面板改值时就落到它名下（而不是全局），各张壁纸互不影响。
    ///
    /// 用「文件名 + 大小」做标识而不是路径：素材库改名后仍能对上；
    /// 也不用全文件哈希，省得每次切壁纸都去读几十 MB。
    /// 文件名变了（用户重命名）会退回默认值——这是唯一可接受的代价，
    /// 比「调一张影响全部」好得多。
    static var currentWallpaperKey: String? {
        didSet {
            guard currentWallpaperKey != oldValue else { return }
            // 换了壁纸：实时层要按新壁纸的值重新应用一次
            NotificationCenter.default.post(name: changed, object: nil,
                                            userInfo: ["key": "wallpaperKey"])
        }
    }

    /// 给一个壁纸文件算出稳定标识。取不到文件信息时返回 nil（退回全局值）。
    static func key(for url: URL?) -> String? {
        guard let url else { return nil }
        let name = url.lastPathComponent
        guard !name.isEmpty else { return nil }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return "\(name)#\(size)"
    }

    /// 按「当前壁纸」读：有专属值用专属值，没有就用 fallback（各张独立，不互相串）。
    private static func readScoped(_ key: String, _ fallback: Double) -> Double {
        guard let k = currentWallpaperKey else { return read(key, fallback) }
        migrateLegacyIfNeeded(key)
        let scoped = prefix + key + "@" + k
        let ud = UserDefaults.standard
        if ud.object(forKey: scoped) != nil { return ud.double(forKey: scoped) }
        return fallback
    }

    /// 按「当前壁纸」写：只写这张自己的槽，**不动全局**。
    /// 曾经顺手把全局也更新成这张的值，结果 B 没有专属值、回退读到被 A 改过的全局，
    /// 又串了一遍（实测抓到的）。全局值只在「迁移老用户旧设置」时读一次。
    private static func writeScoped(_ key: String, _ value: Double) {
        guard let k = currentWallpaperKey else {
            // 还没确定是哪张（理论上不该发生）：退回全局，至少不丢这次改动
            write(key, value)
            return
        }
        UserDefaults.standard.set(value, forKey: prefix + key + "@" + k)
        NotificationCenter.default.post(name: changed, object: nil, userInfo: ["key": key])
    }

    /// 老版本把倍速存成全局单值。升级后第一次按壁纸读时，把那个值迁给「当前这张」，
    /// 然后清掉全局键——之后各张壁纸各走各的，不会再互相串。
    private static func migrateLegacyIfNeeded(_ key: String) {
        guard let k = currentWallpaperKey else { return }
        let ud = UserDefaults.standard
        let scoped = prefix + key + "@" + k
        guard ud.object(forKey: prefix + key) != nil else { return }
        if ud.object(forKey: scoped) == nil {
            ud.set(ud.double(forKey: prefix + key), forKey: scoped)
        }
        ud.removeObject(forKey: prefix + key)
    }

    private static func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double {
        min(hi, max(lo, v))
    }

    // MARK: 实时生效 · 播放层

    /// 播放速度 0.5×…2×，默认 1×。AVPlayer 在这个区间内不会变调（桌面播放本来就是静音）
    static var speed: Double {
        get { clamp(readScoped(Key.speed, 1), 0.5, 2) }
        set { writeScoped(Key.speed, clamp(newValue, 0.5, 2)) }
    }

    /// 只循环视频里的哪一段：起点（秒），默认 0
    static var loopStart: Double {
        get { max(0, readScoped(Key.loopStart, 0)) }
        set { writeScoped(Key.loopStart, max(0, newValue)) }
    }

    /// 循环片段长度（秒），0 = 从起点一直循环到片尾
    static var loopLength: Double {
        get { max(0, readScoped(Key.loopLength, 0)) }
        set { writeScoped(Key.loopLength, max(0, newValue)) }
    }

    /// 明暗 −1…1，0 = 不动画面。用一层白/黑半透明叠层实现，零逐帧成本
    static var brightness: Double {
        get { clamp(readScoped(Key.brightness, 0), -1, 1) }
        set { writeScoped(Key.brightness, clamp(newValue, -1, 1)) }
    }

    /// 交给 `AVPlayerLooper` 的循环区间；整段循环时返回 nil（用默认构造器，行为跟以前完全一样）
    static func loopRange(total: Double) -> CMTimeRange? {
        guard total > 0.6 else { return nil }
        let start = min(loopStart, max(0, total - 0.6))
        let remain = total - start
        let length = loopLength > 0 ? min(loopLength, remain) : remain
        guard length > 0.5, start > 0.01 || length < remain - 0.01 else { return nil }
        return CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                           duration: CMTime(seconds: length, preferredTimescale: 600))
    }

    // MARK: 重新生成后生效 · 导入层

    /// 输出帧率：0 = 跟随源（上限 60，充分利用高帧率片源），否则 24 / 30 / 60
    static var outputFPS: Int {
        get { Int(read(Key.outputFPS, 0)) }
        set { write(Key.outputFPS, Double(newValue)) }
    }

    /// 首尾交叉淡化秒数，0 = 关闭。默认 0.4 秒。
    ///
    /// 默认值的来历：按「过渡带补帧数 / 输出总帧数」这个比例来定。实测同一段
    /// 6.28 秒素材（377 帧，60fps）：
    ///   - 0（关闭）：398 帧，补 21，占比 5.3%
    ///   - 0.4     ：401 帧，补 24，占比 6.0%   ← 取这个
    ///   - 0.8（上限）：425 帧，补 48，占比 11.3%
    /// 0.8 的过渡带是 0.4 的两倍多，会把画面持续运动的壁纸吃出"每圈溶一次"的重影；
    /// 0.4 以内肉眼看不出过渡痕迹。改这个值之前请先跑上面三组对照。
    static var fadeSeconds: Double {
        get { clamp(read(Key.fade, 0.4), 0, 0.8) }
        set { write(Key.fade, clamp(newValue, 0, 0.8)) }
    }

    /// 导入时最长保留多少秒，0 = 不限制
    static var maxDuration: Double {
        get { max(0, read(Key.maxDuration, 0)) }
        set { write(Key.maxDuration, max(0, newValue)) }
    }

    /// 是否用 PerfectLoop（SSIM 区域感知形变）代替内置 blend 交叉淡化做无缝循环。默认开。
    /// 本机若没有带 numpy / opencv / scikit-image 的 python3，会自动回退到 blend，
    /// 这个开关用来强制关闭 PerfectLoop（例如想和旧版行为完全一致时）。
    static var usePerfectLoop: Bool {
        get {
            let ud = UserDefaults.standard
            guard ud.object(forKey: prefix + Key.usePerfectLoop) != nil else { return true }
            return ud.bool(forKey: prefix + Key.usePerfectLoop)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: prefix + Key.usePerfectLoop)
            NotificationCenter.default.post(name: changed, object: nil,
                                            userInfo: ["key": Key.usePerfectLoop])
        }
    }

    /// 首尾淡化关闭（fade=0）时，是否仍自动用 PerfectLoop 消除循环跳变。默认开。
    /// 抖音等短视频首尾画面本来就不相连，硬切会每圈跳一下；开这个就不用手动去调「首尾淡化」。
    /// 只有 PerfectLoop 运行时齐全时才生效，缺依赖时依旧回退到纯转码硬切，不会报错。
    static var autoSeamless: Bool {
        get {
            let ud = UserDefaults.standard
            guard ud.object(forKey: prefix + Key.autoSeamless) != nil else { return true }
            return ud.bool(forKey: prefix + Key.autoSeamless)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: prefix + Key.autoSeamless)
            NotificationCenter.default.post(name: changed, object: nil,
                                            userInfo: ["key": Key.autoSeamless])
        }
    }

    // MARK: 自动暂停策略（运行时，只影响播放不影响画面设置）

    /// 这三类开关都默认开：壁纸是背景，前景该独占资源时主动让路。
    /// 手动关掉某类后，即使条件命中也不暂停；改动经 `changed` 通知让 PlaybackPolicy 立即重判。
    private static func readBool(_ key: String) -> Bool {
        let ud = UserDefaults.standard
        guard ud.object(forKey: prefix + key) != nil else { return true }
        return ud.bool(forKey: prefix + key)
    }

    private static func writeBool(_ key: String, _ value: Bool) {
        UserDefaults.standard.set(value, forKey: prefix + key)
        NotificationCenter.default.post(name: changed, object: nil, userInfo: ["key": key])
    }

    /// 前台应用全屏（含全屏游戏）时暂停，退出全屏原地续播
    static var pauseOnFullscreen: Bool {
        get { readBool(Key.pauseOnFullscreen) }
        set { writeBool(Key.pauseOnFullscreen, newValue) }
    }

    /// 锁屏 / 显示器睡眠时暂停，解锁 / 唤醒续播
    static var pauseOnLock: Bool {
        get { readBool(Key.pauseOnLock) }
        set { writeBool(Key.pauseOnLock, newValue) }
    }

    /// 低电量模式时暂停；注意不是「用电池就停」，插电与否不参与判定
    static var pauseOnLowBattery: Bool {
        get { readBool(Key.pauseOnLowBattery) }
        set { writeBool(Key.pauseOnLowBattery, newValue) }
    }

    /// 网页壁纸帧率上限（默认 30）。Shadertoy 这类 WebGL 页面默认按屏幕刷新率满帧渲染，
    /// 5K 屏上跑在桌面层会把 GPU 拉满、整机发卡；壁纸是背景，30fps 足够。
    /// 可选 15 / 24 / 30 / 60。
    static var webFrameCap: Int {
        get {
            let v = Int(read(Key.webFrameCap, 30))
            return [15, 24, 30, 60].contains(v) ? v : 30
        }
        set {
            write(Key.webFrameCap, Double([15, 24, 30, 60].contains(newValue) ? newValue : 30))
        }
    }

    /// 转码用的实际帧率。默认跟随源帧率、上限 60（不再一刀切砍到 30），选了档位才覆盖。
    /// B 站/抖音的高画质档常有 60fps，砍到 30 会明显损失流畅度，这里跟随源保留。
    static func effectiveFPS(source: Double) -> Int {
        let chosen = outputFPS
        return chosen > 0 ? chosen : max(1, min(60, Int(source.rounded())))
    }

    /// 一键还原：删掉所有键，通知里带 reset 让播放层整体重建一次
    static func reset() {
        for k in [Key.speed, Key.loopStart, Key.loopLength, Key.brightness,
                  Key.outputFPS, Key.fade, Key.maxDuration] {
            UserDefaults.standard.removeObject(forKey: prefix + k)
        }
        NotificationCenter.default.post(name: changed, object: nil, userInfo: ["key": "reset"])
    }
}
