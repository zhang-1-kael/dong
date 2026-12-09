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
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                applyLockScreenFrame(image)
                // 再补一次：偶尔系统会晚一点又重写一遍，补写一次就稳了
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                    applyLockScreenFrame(image)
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

    /// 把锁屏换成这张图。失败不抛（锁屏是锦上添花，不能影响桌面正常播）。
    static func applyLockScreenFrame(_ image: URL) {
        let url = wallpaperIndexURL
        guard let data = try? Data(contentsOf: url),
              var root = (try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil)) as? [String: Any] else { return }

        // 先找一个现成的 Desktop 配置当模板——结构照抄最稳，
        // 自己凭空拼一个系统可能不认。
        let template = (root["SystemDefault"] as? [String: Any])?["Desktop"]

        var wrote = false
        for section in ["AllSpacesAndDisplays", "SystemDefault"] {
            guard var sec = root[section] as? [String: Any],
                  var idle = sec["Idle"] as? [String: Any] else { continue }
            var content = idle["Content"] as? [String: Any] ?? [:]
            var choices = content["Choices"] as? [[String: Any]] ?? []
            var choice = choices.first ?? [:]

            // 用模板里的 Configuration 结构（含 type / url），只替换 url
            var cfg: Data?
            if let t = template as? [String: Any],
               let tc = (t["Content"] as? [String: Any])?["Choices"] as? [[String: Any]],
               let tcfg = tc.first?["Configuration"] as? Data {
                if var inner = (try? PropertyListSerialization.propertyList(
                    from: tcfg, options: [], format: nil)) as? [String: Any] {
                    let encoded = image.absoluteString
                    if var u = inner["url"] as? [String: Any] {
                        u["relative"] = encoded
                        inner["url"] = u
                    } else {
                        inner["url"] = ["relative": encoded]
                    }
                    cfg = try? PropertyListSerialization.data(
                        fromPropertyList: inner, format: .binary, options: 0)
                }
            }
            // 没有模板就自己拼一份（字段名照系统实测结果写）
            if cfg == nil {
                let inner: [String: Any] = [
                    "type": "imageFile",
                    "url": ["relative": image.absoluteString],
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
            root[section] = sec
            wrote = true
        }
        guard wrote,
              let out = try? PropertyListSerialization.data(
                fromPropertyList: root, format: .binary, options: 0) else { return }
        try? out.write(to: url)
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
                setDesktopPicture(frame)
                completion?()
            }
        }
    }
}
