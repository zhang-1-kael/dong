import Foundation

// MARK: - 秒播放（边下边播）
//
// 贴一条链接进来，桌面不用干等下载 + 转码跑完：
// 先拿远端直链在桌面上播原始画面，下载和优化在后台继续，全部做完再换成正式壁纸。
//
// 注意：这里**没有**桌面浮层了。早期版本会在右下角放一枚「预览中 · 下载 42%」的胶囊，
// 用户 2026-12-05 明确要求去掉（桌面上不想有任何常驻 UI），整块 PreviewHUD 已删除。
// 别再手贱加回来 —— 加载状态只在壁纸库窗口 / 菜单面板里显示。

/// 远端直链 + 播放它必须带的请求头。
///
/// B 站 / YouTube 的 CDN 都认 Referer 和浏览器 UA，缺一个就是 403 —— 地址和头必须一起走。
struct PreviewSource {
    let url: URL
    let headers: [String: String]
}

/// 把 yt-dlp 打印出来的两行信息（直链 + 请求头）拼成「现在就能播」的远端地址。
///
/// yt-dlp 在开始下载前（`before_dl`）就会把这条流的直链和它要的请求头打出来，
/// 一次进程两样都拿到。不用为了预览再单独解析一遍页面 —— 每解析一遍都要好几秒，
/// 那是「秒播放」最贵的一笔开销。
enum PreviewResolver {

    /// 只保留真正影响「能不能取到视频」的头。
    ///
    /// Accept 必须换成 */*：yt-dlp 给的是网页的 Accept（text/html…），
    /// 拿它去要视频流有些 CDN 会直接回 406。
    private static let headerWhitelist =
        ["User-Agent", "Referer", "Cookie", "Origin", "Authorization"]

    /// 兜底 UA：有的平台 yt-dlp 不给 User-Agent，但 CDN 不给就 403
    static let fallbackUA =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
        + "(KHTML, like Gecko) Chrome/145.0.0.0 Safari/537.36"

    /// 拼出一个可播的远端源。任一关键项缺失就返回 nil —— 拿不到就老实走原流程，不硬凑。
    static func make(urlLine: String?, headerLine: String?) -> PreviewSource? {
        guard let urlLine else { return nil }
        guard let url = firstPlayableURL(in: urlLine) else { return nil }

        var headers: [String: String] = [:]
        if let headerLine {
            for (key, value) in parseHeaderDict(headerLine)
            where headerWhitelist.contains(key) {
                headers[key] = value
            }
        }
        if headers["User-Agent"] == nil { headers["User-Agent"] = fallbackUA }
        headers["Accept"] = "*/*"
        return PreviewSource(url: url, headers: headers)
    }

    /// 从 yt-dlp 写出来的文本里挑出第一条能播的直链。
    ///
    /// 现在 yt-dlp 的 `--print-to-file` 是覆盖写，一次只留一行；但这是它的实现细节，
    /// 万一以后变成追加（下载音视频两个流各触发一次 before_dl），整段文本就会是多行，
    /// 直接当 URL 解析一定失败、预览静默失效。所以按行拆开逐个试，
    /// 跳过空行和 `NA`（yt-dlp 在拿不到直链时会写这个占位）。
    private static func firstPlayableURL(in text: String) -> URL? {
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("http://") || line.hasPrefix("https://") else { continue }
            if let url = URL(string: line) { return url }
        }
        return nil
    }

    /// 解析 Python 字典字面量：{'User-Agent': 'xxx', 'Referer': 'yyy'}
    static func parseHeaderDict(_ line: String) -> [String: String] {
        var out: [String: String] = [:]
        guard let re = try? NSRegularExpression(pattern: "'([^']+)'\\s*:\\s*'([^']*)'") else {
            return out
        }
        let ns = line as NSString
        re.enumerateMatches(in: line, range: NSRange(location: 0, length: ns.length)) { m, _, _ in
            guard let m, m.numberOfRanges >= 3 else { return }
            // 同一个头出现多次（多行时）以第一个为准：那是主视频流的头
            let key = ns.substring(with: m.range(at: 1))
            if out[key] == nil { out[key] = ns.substring(with: m.range(at: 2)) }
        }
        return out
    }
}
