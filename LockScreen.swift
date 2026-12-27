import Foundation
import AVFoundation
import Cocoa

/// 锁屏同步。
///
/// macOS 的锁屏画面 = 当前**桌面壁纸**。桌面本身由覆盖窗口放视频，所以做法是：
/// 把桌面壁纸设成当前视频里的一帧——锁屏看到同一张画，桌面看到视频在动。
/// （不写系统航拍库，因此不需要管理员权限，也不会被系统回退。）
enum LockScreen {

    static let home = FileManager.default.homeDirectoryForCurrentUser
    static var base: URL { home.appendingPathComponent("Library/Application Support/VideoWallpaper") }
    static var framesDir: URL { base.appendingPathComponent("locks") }

    static func frameURL(for video: URL) -> URL {
        framesDir.appendingPathComponent(video.deletingPathExtension().lastPathComponent + ".jpg")
    }

    /// 从视频里抽一帧存成图片（同一段视频只抽一次）
    static func ensureFrame(for video: URL) -> URL? {
        let fm = FileManager.default
        try? fm.createDirectory(at: framesDir, withIntermediateDirectories: true)
        let out = frameURL(for: video)

        let vDate = (try? fm.attributesOfItem(atPath: video.path))?[.modificationDate] as? Date ?? .distantPast
        let fDate = (try? fm.attributesOfItem(atPath: out.path))?[.modificationDate] as? Date ?? .distantPast
        if fm.fileExists(atPath: out.path), fDate >= vDate { return out }

        let asset = AVURLAsset(url: video)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        let dur = CMTimeGetSeconds(asset.duration)
        let t = (dur.isFinite && dur > 1) ? dur * 0.35 : 0.5

        let screen = NSScreen.main?.frame.size ?? CGSize(width: 1600, height: 1000)
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        gen.maximumSize = CGSize(width: screen.width * scale, height: screen.height * scale)

        guard let cg = try? gen.copyCGImage(at: CMTime(seconds: t, preferredTimescale: 600), actualTime: nil)
        else { return nil }
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.92])
        else { return nil }
        try? data.write(to: out)
        return out
    }

    /// 把图片设为桌面壁纸（每块屏幕都设），锁屏随之同步
    /// 抽帧时已按屏幕比例裁过，用默认缩放即可铺满
    ///
    /// **必须走串行队列**：实测 `setDesktopImageURL` 是**异步生效**的——
    /// 刚设完立刻读回是旧值，约 1.5 秒后才真正切换（2026-12-09 本机实测）。
    /// 后果：短时间连续切壁纸（点缩略图、导入收尾、启动）时多次写入会互相覆盖，
    /// 最终落地的可能是先前某一张，表现为「锁屏跟桌面不是同一张」。
    private static let desktopQueue = DispatchQueue(label: "vw.lockscreen.desktop")

    static func setDesktopPicture(_ image: URL) {
        desktopQueue.async {
            // 1) 桌面：官方 API 就够，它只影响 Desktop 段
            for screen in NSScreen.screens {
                try? NSWorkspace.shared.setDesktopImageURL(image, for: screen, options: [:])
            }
            // 2) 锁屏：**官方 API 管不到**，必须直接写 Index.plist 的 Idle 段。
            //    **必须等系统写完桌面之后再写**：`setDesktopImageURL` 是异步落盘的，
            //    它会把整个 Index.plist 按内存状态重写一遍，Idle 段也会被写成 default。
            //    如果我们在它落盘之前写 Idle，就会被它覆盖掉（实测：紧挨着写无效，
            //    等 2~3 秒后再写就稳住了）。所以这里延迟 + 稍后再补一次。
            // 把读写挪到后台队列（原来在 main 上做 ~4ms 文件 IO，连切壁纸时会卡 UI）
            // ① t=0：立刻写一次，锁屏先跟上，把 5 秒不一致窗口压到接近 0
            // ② t=2.5s：等 setDesktopImageURL 落盘后系统会重写 plist、把 Idle 打回 default，必须补
            // ③ t=4.5s：偶尔系统还会晚点再重写一遍，再补一次
            // 用全局后台队列阻塞等待（不能阻塞 main / 也不能阻塞 desktopQueue 自己）。
            func later(_ delay: TimeInterval, _ work: @escaping () -> Void) {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: work)
            }
            applyLockScreenFrame(image)          // ① 立刻写（窗口 5s → ≈0）
            later(2.5) {
                applyLockScreenFrame(image)      // ② 系统落盘重写后补
                later(2.0) {
                    applyLockScreenFrame(image)  // ③ 再补一次
                }
            }
        }
    }

    // MARK: 锁屏（macOS 26 起与桌面分开）
    //
    // **这里踩过一个坑（2026-12-09 查了整整一轮）**：
    // 老版本 macOS 里「桌面壁纸 = 锁屏壁纸」，所以早年这套代码只调
    // `NSWorkspace.setDesktopImageURL` 就够了——设桌面顺带把锁屏也改了。
    // 但从新版（本机实测 26.7.3）开始，系统把两者拆成 `Index.plist` 里两套独立配置：
    //   - `SystemDefault.Desktop` / `Spaces[].Desktop` / `Displays[].Desktop` → 桌面
    //   - `SystemDefault.Idle`    / `AllSpacesAndDisplays.Idle`              → **锁屏**
    // `setDesktopImageURL` 只写 Desktop，Idle 段纹丝不动。
    // 于是 App 里「抽一帧当锁屏」看着在跑、抽帧文件也生成了，锁屏却一直是旧图
    // （本机 Idle 段的 LastSet 停在 11-26，正是那次系统升级之后）。
    //
    // 结论：锁屏必须直接改 `Index.plist` 的两个 Idle 段。
    // 做法是把 Desktop 段的 Configuration 结构（二进制 plist：type=imageFile + url）
    // 复制一份、换掉 url 再写进去——结构必须和系统自己写的一致，否则不认。

    static var wallpaperIndexURL: URL {
        home.appendingPathComponent("Library/Application Support/com.apple.wallpaper/Store/Index.plist")
    }

    /// 最近一次成功读取的系统配置缓存（写入失败时用它回滚）
    private static var lastGoodIndex: Data?

    /// 把锁屏换成这张图。
    ///
    /// **全程不抛、不崩、不破坏用户壁纸**——锁屏是锦上添花，绝不能因为写失败
    /// 把用户的系统壁纸配置搞坏。三重保护：
    ///   1. 解析不出来（系统改结构了 / 文件损坏）→ 直接放弃，一个字节都不写。
    ///   2. 写完立刻读回校验，Idle 段没变成我们要的值 → 用备份回滚。
    ///   3. 每次成功都留一份 lastGoodIndex，作为下一次回滚的依据。
    static func applyLockScreenFrame(_ image: URL) {
        let url = wallpaperIndexURL
        guard let data = try? Data(contentsOf: url) else { return }
        // 保护 1：解析失败就收手。系统改了格式时这里会挡住，不会写坏。
        guard let root = (try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil)) as? [String: Any] else { return }
        // 至少要有一个 Idle 段，否则不是我们认识的结构
        let hasIdle = ["AllSpacesAndDisplays", "SystemDefault"].contains { sec in
            (root[sec] as? [String: Any])?["Idle"] is [String: Any]
        }
        guard hasIdle else { return }

        lastGoodIndex = data

        guard var newRoot = root as [String: Any]? else { return }
        // 先找一个现成的 Desktop 配置当模板——结构照抄最稳，
        // 自己凭空拼一个系统可能不认。
        let template = (root["SystemDefault"] as? [String: Any])?["Desktop"]
        let encoded = image.absoluteString

        var wrote = false
        for section in ["AllSpacesAndDisplays", "SystemDefault"] {
            guard var sec = newRoot[section] as? [String: Any],
                  var idle = sec["Idle"] as? [String: Any] else { continue }
            var content = idle["Content"] as? [String: Any] ?? [:]
            var choices = content["Choices"] as? [[String: Any]] ?? []
            var choice = choices.first ?? [:]

            // 用模板里的 Configuration 结构（含 type / url），只替换 url
            var cfg: Data?
            if let t = template as? [String: Any],
               let tc = (t["Content"] as? [String: Any])?["Choices"] as? [[String: Any]],
               let tcfg = tc.first?["Configuration"] as? Data,
               var inner = (try? PropertyListSerialization.propertyList(
                    from: tcfg, options: [], format: nil)) as? [String: Any] {
                if var u = inner["url"] as? [String: Any] {
                    u["relative"] = encoded
                    inner["url"] = u
                } else {
                    inner["url"] = ["relative": encoded]
                }
                cfg = try? PropertyListSerialization.data(
                    fromPropertyList: inner, format: .binary, options: 0)
            }
            // 没有模板就自己拼一份（字段名照系统实测结果写）
            if cfg == nil {
                let inner: [String: Any] = [
                    "type": "imageFile",
                    "url": ["relative": encoded],
                ]
                cfg = try? PropertyListSerialization.data(
                    fromPropertyList: inner, format: .binary, options: 0)
            }
            guard let cfg else { continue }

            choice["Provider"] = "com.apple.wallpaper.choice.image"
            choice["Configuration"] = cfg
            if choices.isEmpty { choices = [choice] } else { choices[0] = choice }
            content["Choices"] = choices
            idle["Content"] = content
            // LastSet 用系统同款格式：yyyy-MM-dd HH:mm:ss.SSSSSS
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSSSS"
            f.locale = Locale(identifier: "en_US_POSIX")
            idle["LastSet"] = f.string(from: Date())
            sec["Idle"] = idle
            newRoot[section] = sec
            wrote = true
        }
        guard wrote,
              let out = try? PropertyListSerialization.data(
                fromPropertyList: newRoot, format: .binary, options: 0) else { return }

        // 保护 3：写之前再确认一次「输出能被解析」，防止写进去半截坏文件
        guard (try? PropertyListSerialization.propertyList(
                from: out, options: [], format: nil)) != nil else { return }

        do {
            try out.write(to: url)
        } catch {
            return
        }

        // 保护 2：读回校验。系统（或它后面的 agent）不认我们的写法时，把原文件还回去。
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            guard let check = try? Data(contentsOf: url),
                  let croot = (try? PropertyListSerialization.propertyList(
                    from: check, options: [], format: nil)) as? [String: Any] else { return }
            let target = image.lastPathComponent
            let got = screenshotNameFromIdle(croot)
            // 只有「明确读到了别的图」才回滚；读不到（结构变了）就交给下一轮重试，
            // 免得把用户刚改好的东西又冲掉。
            if let got, got != target, let good = lastGoodIndex, good != check {
                try? good.write(to: url)
            }
        }
    }

    /// 从根字典里取出 Idle 段当前指向的文件名（取不到返回 nil）
    static func screenshotNameFromIdle(_ root: [String: Any]) -> String? {
        for section in ["AllSpacesAndDisplays", "SystemDefault"] {
            guard let sec = root[section] as? [String: Any],
                  let idle = sec["Idle"] as? [String: Any],
                  let ch = ((idle["Content"] as? [String: Any])?["Choices"] as? [[String: Any]])?.first,
                  let cfg = ch["Configuration"] as? Data,
                  let inner = (try? PropertyListSerialization.propertyList(
                    from: cfg, options: [], format: nil)) as? [String: Any],
                  let u = inner["url"] as? [String: Any],
                  let rel = u["relative"] as? String else { continue }
            let path = rel.replacingOccurrences(of: "file://", with: "")
                .removingPercentEncoding ?? rel
            return (path as NSString).lastPathComponent
        }
        return nil
    }

    // MARK: 记住并恢复用户原本的壁纸

    private static var originalKey = "vw.lockscreen.originalPicture"

    /// 有没有记下过用户原本的壁纸
    static var hasOriginal: Bool {
        if let path = UserDefaults.standard.string(forKey: originalKey),
           FileManager.default.fileExists(atPath: path) {
            return true
        }
        return false
    }

    /// 第一次要覆盖系统壁纸之前，把用户原本那张记下来。
    ///
    /// 两个容易踩的坑（2026-12-09 实测都踩到了）：
    /// 1. 只在「还没有记录」时记。连切几张时若每次都记，会把中间那张误当原图。
    /// 2. **绝不能把我们自己推送过的锁屏帧当成原图**：帧都存在 `framesDir` 里，
    ///    所以路径落在 framesDir 下一律不记。第一版没做这个判断，结果记下来的是
    ///    「上一次我们自己设的那帧」，等于把自己的图当成用户的原壁纸，恢复时毫无意义。
    static func rememberOriginalIfNeeded() {
        let d = UserDefaults.standard
        guard d.string(forKey: originalKey) == nil else { return }
        guard let first = NSScreen.screens.first,
              let cur = NSWorkspace.shared.desktopImageURL(for: first) else { return }
        // 是我们自己抽的帧 -> 不是用户的原始壁纸，不记
        let framesPath = framesDir.standardizedFileURL.path
        guard !cur.standardizedFileURL.path.hasPrefix(framesPath) else { return }
        d.set(cur.path, forKey: originalKey)
    }

    /// 关掉壁纸时把系统壁纸恢复成用户原来那张。
    /// 不恢复的后果：用户关了 Dòng，锁屏/桌面仍是我们最后抽的那一帧，
    /// 他原来选的壁纸等于被吃掉了（2026-12-09 用户反馈过）。
    static func restoreOriginal() {
        let d = UserDefaults.standard
        guard let path = d.string(forKey: originalKey) else { return }
        let url = URL(fileURLWithPath: path)
        // 原图已经不在（用户删了）就别设了，否则又是一条悬空引用
        guard FileManager.default.fileExists(atPath: path) else {
            d.removeObject(forKey: originalKey)
            return
        }
        setDesktopPicture(url)
    }

    /// 最近一次请求的壁纸——短暂连点很多张时，只让最后一张真正落地。
    /// 不这么做的话，几十次写入会排队挤在异步窗口里互相覆盖（见 setDesktopPicture 注释）。
    private static let latestLock = NSLock()
    private static var latestRequested: URL?

    /// 对外入口：把锁屏换成这段视频的画面
    static func apply(video: URL, completion: (() -> Void)? = nil) {
        latestLock.lock()
        latestRequested = video
        latestLock.unlock()

        DispatchQueue.global(qos: .utility).async {
            guard let frame = ensureFrame(for: video) else {
                DispatchQueue.main.async { completion?() }
                return
            }
            // 抽帧耗时可能几百毫秒，这期间用户又选了别的：这次就别写了，
            // 免得旧的那张后发先至，把新的盖掉。
            latestLock.lock()
            let isStale = latestRequested != video
            latestLock.unlock()
            guard !isStale else {
                DispatchQueue.main.async { completion?() }
                return
            }
            DispatchQueue.main.async {
                // 记下当前该用的帧（看门狗靠它判断 Idle 有没有被系统写走）
                latestLock.lock()
                desiredLockFrame = frame
                latestLock.unlock()
                setDesktopPicture(frame)
                completion?()
            }
        }
    }

    // MARK: - 看门狗：系统会把 Idle 段写回 default，我们得盯着补写

    /// 最近一次「该显示的锁屏帧」。看门狗发现 Idle 不是它，就重写一次。
    /// 为什么需要它：`setDesktopImageURL` 是异步落盘的，系统完成后会把整份
    /// Index.plist 按内存状态重写一遍，**Idle 段被写回 default**（2026-12-23 实测：
    /// 锁屏段的 LastSet 停在 11-26，一直没被保留）。App 写进去的值撑不了多久。
    private static var desiredLockFrame: URL?
    private static var watchdogTimer: Timer?
    private static var lastWatchdogCheck = Date.distantPast
    /// 连续失败太多次就放弃本轮（比如系统结构真变了），25 次 ≈ 5 分钟
    private static var watchdogRetries = 0

    /// 启动看门狗。幂等——重复调用只起一个 Timer。
    ///
    /// 轮询间隔 3 秒（2026-12-23 从 12 秒改下来）：12 秒时存在一个最多 12 秒的
    /// 「锁屏瞬间撞上系统写回 default」窗口，表现为锁屏是旧图、解锁再锁就对。
    /// 3 秒把窗口压到 3 秒以内；读一个几 KB 的 plist 开销可以忽略。
    static func startWatchdog() {
        DispatchQueue.main.async {
            guard watchdogTimer == nil else { return }
            let t = Timer(timeInterval: 3, repeats: true) { _ in
                watchdogCheck()
            }
            t.tolerance = 1
            RunLoop.main.add(t, forMode: .common)
            watchdogTimer = t
            // 锁屏通知兜底：系统发出「即将锁屏」时再抢写一次，赶在那一帧渲染前。
            // 注意这些通知**可能**在锁屏画面渲染之后才到（见 watchLockScreen），
            // 所以只是尽力而为，不保证一定赶上。
            let dnc = DistributedNotificationCenter.default()
            if lockObserver == nil {
                lockObserver = dnc.addObserver(
                    forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
                ) { _ in
                    watchdogCheck(force: true)
                }
            }
        }
    }

    static func stopWatchdog() {
        DispatchQueue.main.async {
            watchdogTimer?.invalidate()
            watchdogTimer = nil
            if let o = lockObserver {
                DistributedNotificationCenter.default().removeObserver(o)
                lockObserver = nil
            }
        }
    }

    private static var lockObserver: NSObjectProtocol?

    private static func watchdogCheck(force: Bool = false) {
        latestLock.lock()
        let want = desiredLockFrame
        latestLock.unlock()
        guard let want else { return }
        guard let data = try? Data(contentsOf: wallpaperIndexURL),
              let root = (try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil)) as? [String: Any] else { return }
        let target = want.lastPathComponent

        // 两个 Idle 段：任意一个不是目标就重写（系统只写回其中一个也要修）
        var anyIdle = false
        var allMatch = true
        for sec in ["AllSpacesAndDisplays", "SystemDefault"] {
            guard let idle = (root[sec] as? [String: Any])?["Idle"] as? [String: Any] else { continue }
            anyIdle = true
            if idleScreenshotName(idle) != target { allMatch = false }
        }
        guard anyIdle, !allMatch else {
            watchdogRetries = 0
            return
        }
        // 真的被写走了 → 补写（节流：至少隔 8 秒一次，避免和系统互抢）。
        // 锁屏通知触发时 force=true，跳过节流——那一下最重要，不能等。
        if !force {
            guard Date().timeIntervalSince(lastWatchdogCheck) > 8 else { return }
        }
        lastWatchdogCheck = Date()
        watchdogRetries += 1
        guard watchdogRetries <= 25 else {
            // 一直修不好：不再折腾，下一次切壁纸会重新开始
            return
        }
        applyLockScreenFrame(want)
        // 异步确认一次：如果系统又覆盖回去，下一轮（12 秒后）还会看到并再修
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            guard let again = try? Data(contentsOf: wallpaperIndexURL),
                  let r2 = (try? PropertyListSerialization.propertyList(
                    from: again, options: [], format: nil)) as? [String: Any] else { return }
            var ok = true
            for sec in ["AllSpacesAndDisplays", "SystemDefault"] {
                if let idle = (r2[sec] as? [String: Any])?["Idle"] as? [String: Any] {
                    if idleScreenshotName(idle) != target { ok = false }
                }
            }
            if ok { watchdogRetries = 0 }
        }
    }

    /// 从某个 Idle 段里取出指向的文件名（和 screenshotNameFromIdle 同一套解码，
    /// 只是按「单个段」看，不只看第一个匹配段）。
    private static func idleScreenshotName(_ idle: [String: Any]) -> String? {
        guard let ch = ((idle["Content"] as? [String: Any])?["Choices"] as? [[String: Any]])?.first,
              let cfg = ch["Configuration"] as? Data,
              let inner = (try? PropertyListSerialization.propertyList(
                from: cfg, options: [], format: nil)) as? [String: Any],
              let u = inner["url"] as? [String: Any],
              let rel = u["relative"] as? String else { return nil }
        let path = rel.replacingOccurrences(of: "file://", with: "")
            .removingPercentEncoding ?? rel
        return (path as NSString).lastPathComponent
    }
}
