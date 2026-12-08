import Foundation

// MARK: - B 站「秒播」快车道
//
// 为什么要有这条路：yt-dlp 解析 B 站要 8~9 秒（WBI 签名、多次 API 往返、格式筛选），
// 而 B 站官方接口两次调用一共只要 0.3 秒，返回的还是一条**完整 mp4**（不是 DASH 分片），
// AVPlayer 实测 0.71 秒 ready、1.13 秒出第一帧。
//
// 所以贴 B 站链接时，这里先抢一条低清直链让桌面立刻动起来；
// yt-dlp 那条老路照旧在后台跑（正式壁纸要高清），两边互不干扰，
// 谁先能播谁先上桌面。
//
// 这条路只服务「预览」：低清、能看、起得快。清晰度不重要 —— 反正几十秒后
// 就会被处理好的正式壁纸顶掉。

enum BilibiliFastPreview {

    // MARK: 链接解析

    struct VideoID {
        let bvid: String?
        let avid: String?
        /// 分 P 序号，从 1 开始
        let page: Int

        /// 播放时必须要带的 Referer。太少（比如只给 https://www.bilibili.com/）
        /// 有些 CDN 会 403，给到具体视频页最稳。
        var referer: String {
            if let bvid { return "https://www.bilibili.com/video/\(bvid)" }
            if let avid { return "https://www.bilibili.com/video/av\(avid)" }
            return "https://www.bilibili.com/"
        }
    }

    /// 这条链接是不是 B 站。只做粗筛，真正的解析交给后面。
    static func isBilibiliLink(_ link: String) -> Bool {
        let l = link.lowercased()
        if l.contains("bilibili.com") || l.contains("b23.tv") || l.contains("bili2233.cn") {
            return true
        }
        // 有些人会只贴 BV 号或 av 号
        return link.range(of: "BV[0-9A-Za-z]{10}", options: .regularExpression) != nil
            || link.range(of: "^av[0-9]+$", options: .regularExpression) != nil
    }

    // MARK: 配置

    /// 预览用的清晰度，从高往低试。
    ///
    /// 直接要最高的（127 = 8K）：B 站会按账号 / 登录状态自动截到「这条视频实际能给的最高档」，
    /// 返回的 `data.quality` 就是最终拿到的档位。所以一次请求就能拿到当前条件下最好的。
    /// 只有拿不到 durl（接口报错 / 该档位不走 durl）时才往下退一档重试。
    ///
    /// 早期版本为了抢首帧固定要 360P，结果预览是糊的、换来正式壁纸时画质突然变清楚 ——
    /// 用户明确要求「不要有画质的偏差」，所以改成能拿多高拿多高：
    /// 实测 720P 首帧 2.95 秒，仍在一秒级可用范围，比 360P 只多 1.8 秒。
    private static let qualityChain = [127, 120, 80, 64, 32, 16]

    /// 总预算。超时就放弃，让 yt-dlp 的老路接管。
    /// 「秒播」的意义就在快 —— 宁可退回慢路，也不能让用户盯着「正在解析」干等。
    private static let budget: TimeInterval = 6

    /// 单次请求最多给多久。留出余量给后面的请求。
    private static let requestTimeout: TimeInterval = 3

    /// 独立队列：所有阻塞都发生在这里，绝不碰主线程的 run loop。
    private static let queue = DispatchQueue(label: "dong.bili.fastpreview", qos: .userInitiated)

    /// 走 URLSession 的会话。短超时 + 不吃缓存：直链带签名，缓存下来也是废的。
    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = requestTimeout
        cfg.timeoutIntervalForResource = budget
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg)
    }()

    // MARK: 入口

    /// 解析一条 B 站链接，拿到能立刻播的低清直链。
    ///
    /// - Note: `completion` 在**后台队列**回调，调用方自己切回主线程。
    ///   失败一律给 nil —— 调用方不需要区分「解析失败」和「这视频看不了」，
    ///   两种情况都是「老实等 yt-dlp 那条路」。
    static func resolve(link: String, completion: @escaping (PreviewSource?) -> Void) {
        queue.async {
            let started = Date()
            func left() -> TimeInterval { max(0, budget - Date().timeIntervalSince(started)) }

            // 1. 抠出 BV / av 号。短链（b23.tv）得先展开成真实地址。
            var id = parse(link)
            if id == nil, let expanded = expandShortLink(link, timeout: min(requestTimeout, left())) {
                id = parse(expanded)
            }
            guard let videoID = id else { completion(nil); return }

            // 2. 取 cid（分 P 要按下标取对应的 cid）
            guard let cid = fetchCID(videoID, timeout: min(requestTimeout, left())) else {
                completion(nil)
                return
            }

            // 3. 逐级试清晰度。拿到一条就走。
            for qn in qualityChain {
                if left() < 0.5 { break }
                if let src = fetchPlayURL(videoID, cid: cid, qn: qn, timeout: min(requestTimeout, left())) {
                    completion(src)
                    return
                }
            }
            completion(nil)
        }
    }

    // MARK: 链接解析

    /// 从各种形态的 B 站链接里抠出视频号和分 P。
    private static func parse(_ link: String) -> VideoID? {
        let page = pageNumber(in: link)

        if let r = link.range(of: "BV[0-9A-Za-z]{10}", options: .regularExpression) {
            return VideoID(bvid: String(link[r]), avid: nil, page: page)
        }
        // av 号只在整条链接「就是个 av 号」或是 av 链接参数时才认，
        // 否则容易在别的站的 URL 里误伤。
        if let r = link.range(of: "av[0-9]+", options: .regularExpression) {
            return VideoID(bvid: nil, avid: String(link[r].dropFirst(2)), page: page)
        }
        return nil
    }

    /// 取 `?p=3` 这种分 P 参数，没有就是第 1 P。
    private static func pageNumber(in link: String) -> Int {
        guard let r = link.range(of: "[?&]p=([0-9]+)", options: .regularExpression) else { return 1 }
        let digits = link[r].filter { $0.isNumber }
        return max(1, Int(digits) ?? 1)
    }

    /// b23.tv / bili2233.cn 短链展开。跟着 302 走，最终地址在响应的 URL 上。
    private static func expandShortLink(_ link: String, timeout: TimeInterval) -> String? {
        let l = link.lowercased()
        guard l.contains("b23.tv") || l.contains("bili2233.cn"), timeout > 0.3 else { return nil }
        guard let url = URL(string: normalizedURLString(link)) else { return nil }

        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.setValue(PreviewResolver.fallbackUA, forHTTPHeaderField: "User-Agent")

        var finalURL: String?
        let sem = DispatchSemaphore(value: 0)
        session.dataTask(with: req) { _, resp, _ in
            if let http = resp as? HTTPURLResponse, let u = http.url {
                finalURL = u.absoluteString
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + timeout + 0.5)
        return finalURL
    }

    /// 有人贴的链接不带 scheme（`www.bilibili.com/video/BV...`），补一个。
    private static func normalizedURLString(_ link: String) -> String {
        let t = link.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("http://") || t.hasPrefix("https://") { return t }
        return "https://" + t
    }

    // MARK: API

    /// view 接口 → cid。分 P 视频要给对应的那一 P，不然预览播的是第 1 P。
    private static func fetchCID(_ id: VideoID, timeout: TimeInterval) -> Int? {
        var comps = URLComponents(string: "https://api.bilibili.com/x/web-interface/view")!
        if let bvid = id.bvid {
            comps.queryItems = [URLQueryItem(name: "bvid", value: bvid)]
        } else if let avid = id.avid {
            comps.queryItems = [URLQueryItem(name: "aid", value: avid)]
        } else {
            return nil
        }
        guard let url = comps.url,
              let json = getJSON(url, referer: id.referer, timeout: timeout),
              json["code"] as? Int == 0,
              let data = json["data"] as? [String: Any] else { return nil }

        if let pages = data["pages"] as? [[String: Any]],
           id.page >= 1, id.page <= pages.count,
           let cid = pages[id.page - 1]["cid"] as? Int {
            return cid
        }
        return data["cid"] as? Int
    }

    /// playurl 接口 → 低清完整 mp4。
    ///
    /// `fnval=0` 是关键：不加它 B 站会回 DASH（视频轨 + 音频轨分开的 .m4s 分片），
    /// 那种流 AVPlayer 单挂播不了，还得套 looper。`fnval=0` 回的是 durl —— 一条完整 mp4，
    /// 直接能播，首帧还快。
    private static func fetchPlayURL(_ id: VideoID, cid: Int, qn: Int, timeout: TimeInterval) -> PreviewSource? {
        var comps = URLComponents(string: "https://api.bilibili.com/x/player/playurl")!
        var items = [
            URLQueryItem(name: "cid", value: "\(cid)"),
            URLQueryItem(name: "qn", value: "\(qn)"),
            URLQueryItem(name: "fnval", value: "0"),
            URLQueryItem(name: "fnver", value: "0"),
            URLQueryItem(name: "fourk", value: "0")
        ]
        if let bvid = id.bvid {
            items.append(URLQueryItem(name: "bvid", value: bvid))
        } else if let avid = id.avid {
            items.append(URLQueryItem(name: "avid", value: avid))
        }
        comps.queryItems = items

        guard let url = comps.url,
              let json = getJSON(url, referer: id.referer, timeout: timeout),
              json["code"] as? Int == 0,
              let data = json["data"] as? [String: Any],
              let durl = data["durl"] as? [[String: Any]],
              let first = durl.first,
              let s = first["url"] as? String,
              let videoURL = URL(string: s) else { return nil }

        return PreviewSource(url: videoURL, headers: [
            "User-Agent": PreviewResolver.fallbackUA,
            "Referer": id.referer,
            "Accept": "*/*"
        ])
    }

    /// 同步 GET 一段 JSON。
    ///
    /// 这里的 `sem.wait()` 是安全的 —— 整条 resolve 都跑在私有后台队列上，
    /// 阻塞的是那条队列，不是主线程的 run loop。
    /// （之前踩过的坑：在主线程 wait 会把 run loop 堵死，AVPlayer 永远不 ready。）
    private static func getJSON(_ url: URL, referer: String, timeout: TimeInterval) -> [String: Any]? {
        guard timeout > 0.3 else { return nil }

        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.setValue(PreviewResolver.fallbackUA, forHTTPHeaderField: "User-Agent")
        req.setValue(referer, forHTTPHeaderField: "Referer")
        req.setValue("*/*", forHTTPHeaderField: "Accept")

        var result: [String: Any]?
        let sem = DispatchSemaphore(value: 0)
        session.dataTask(with: req) { data, _, _ in
            if let data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                result = obj
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + timeout + 0.5)
        return result
    }
}
