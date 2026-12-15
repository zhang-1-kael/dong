import Foundation
import AppKit
import WebKit
import AVFoundation
import UniformTypeIdentifiers

/// 抖音专用抓取器。
///
/// 为什么不用 yt-dlp：抖音 2026 年的 Argus 安全墙要求 `UIFID` 设备指纹 cookie，
/// 这个 cookie 只有抖音网页的 JS 真正跑起来才会生成；yt-dlp 自己不算签名
/// （源码里至今是 `TODO: Run verification challenge code`），所以无论借不借浏览器
/// cookie 都只会拿到 `Blocked by ArgusSecurityPlugin Uifid Not Found`。
///
/// 这里的做法：用系统自带的 WKWebView 打开抖音页面，让抖音自己的 JS 完成签名和请求，
/// 我们在旁边 hook 它发出的详情接口响应，把里面的视频 / 实况图直链取出来下载。
/// WKWebView 是 Safari 内核、指纹接近真实浏览器，比 headless Chrome 更不容易触发验证码。
final class DouyinWebFetcher: NSObject, WKScriptMessageHandler, WKNavigationDelegate {

    struct Failure: LocalizedError {
        let message: String
        /// 是不是「等页面等到超时」这一类：fetch() 会在这类失败上附加页面状态探针
        var isTimeout: Bool = false
        var errorDescription: String? { message }
    }

    /// 抓取过程的诊断日志。用户真机上出现过「harness 全绿、App 里却超时」的环境差异
    /// （2026-11-16：同链接 CLI 后台线程 9s 成功，App 两轮 45s 超时），
    /// 关键节点必须留痕，出问题才能从 Console / 终端回放定位。
    ///
    /// 只走统一日志（`log show --predicate 'subsystem == ...'` / Console.app 都能查）。
    /// **不要**往桌面 / 家目录写文件：那是排查期临时加的，用户 2026-12-10 明确说过
    /// 「诊断那套不能带进发布版」，临时写盘的做法已删除，别再复活。
    static func diag(_ s: @autoclosure () -> String) {
        NSLog("[VWDouyin] \(s())")
    }

    /// 下载图片用的浏览器 UA（download 视频那条也用同一串，集中在这里避免分叉）。
    static let ua = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
                  + "(KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    /// 从页面 URL 里推一个还行的壁纸名：note/<id> → 「抖音图文 <id>」。
    static func pageTitle(from link: String) -> String {
        if let id = awemeID(from: link) { return "抖音图文 \(id)" }
        return "抖音图文"
    }

    /// 从详情接口里解析出的一条可下载素材
    private struct Media {
        let title: String
        let urls: [String]      // 视频候选直链，按画质降序（高码率 > 默认档 > 带水印兜底）
        let isLivePhoto: Bool   // 是否来自实况图（image_post_info）
        // F5.6：纯图文笔记没有视频轨，但 images[].url_list 里有高清静态图（实测 2364×1774）。
        // 下载成图片交给下游 importStillImage 做成静态壁纸，不再拒绝这类内容。
        let stillImageURLs: [String]
    }

    /// 带画质分数的候选直链。用于把 bit_rate 档位里的高画质档排到默认档前面。
    private struct ScoredURL {
        let url: String
        let score: Double   // 画质分（像素数为主 + 码率/帧率微调），越大越优先
        let order: Int      // 同分时的稳定顺序
    }

    private let handlerName = "__vwDetail"
    private let probeName = "__vwProbe"
    private let ssrName = "__vwSSR"
    private let captchaName = "__vwCaptcha"
    private var webView: WKWebView?
    private var hostWindow: NSWindow?
    private var captured: Media?
    private var cookieHeader = ""
    private var onStage: ((String) -> Void)?
    /// 本轮是否已经把验证窗口显示给用户：避免心跳每 3 秒重复弹提示。
    private var captchaShown = false
    /// 检测到验证页后，等待截止时间延长到这里（用户手动过滑块要时间）。
    private var captchaGraceUntil: Date?
    /// 页面心跳探针最近一次回报的状态：当前 URL + 页面标题。
    /// JS 被系统节流（App Nap / occlusion）时心跳会停——超时报错时靠它还原页面死在哪一步。
    private var pageState: (url: String, title: String)?
    /// 秒播放：直链一截获就回调（不等下载完），外面可以先把画面播起来
    var onResolved: ((URL, [String: String]) -> Void)?
    /// 下载字节进度（0~1）。菜单栏那颗果冻就是靠它填色的——
    /// 抖音这条路以前完全不报进度，用户只能看着它晃、不知道下到哪儿了。
    var onProgress: ((Double) -> Void)?
    /// 图文笔记没有详情接口时，从 SSR 页面 DOM 里捞到的素材直链（视频轨/静态图）。
    /// `awemeID` 是这张图「属于哪条内容」——由 JS 侧尽量标出来；标不出来就是空串，
    /// 空串的素材**不能**直接拿去当兜底（见 fetch 末尾的 covers 过滤）。
    private var ssrCandidates: [(kind: String, w: Int, h: Int, url: String, awemeID: String)] = []

    /// 同步抓取：返回下载好的本地文件。可在主线程或后台线程调用。
    func fetch(_ link: String, into dir: URL, ffmpeg: URL?,
               onStage: ((String) -> Void)?) throws -> URL {
        self.onStage = onStage
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        // App 是 LSUIElement 菜单栏应用，主线程平时几乎空闲，抓取期间 macOS 可能
        // 对整个进程 App Nap，把 WKWebView 页面里的 JS 定时器冻住、详情接口发不出来。
        // 抓取期间显式声明「用户发起的活动」，禁止系统打盹。
        let activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep,
            reason: "Dòng 正在抓取抖音视频")

        let page = Self.resolvePageURL(link)
        Self.diag("fetch 开始: \(link) → 页面 \(page)")
        DispatchQueue.main.async { onStage?("正在打开抖音页面…") }

        // 无论成功、超时还是抛错都要清理：断开 WKUserContentController → self 的强引用，
        // 同时保证 WKWebView 的所有视图操作都在主线程执行（见 cleanupWebView 注释）。
        defer {
            ProcessInfo.processInfo.endActivity(activity)
            cleanupWebView()
        }

        // 同一条内容抖音可能以 /note/（图文、实况图）或 /video/ 呈现，两种页面
        // 返回的详情字段不同：note 页才有 image_post_info，video 页才有 play_addr。
        // 先用用户给的原形态；若抓到的直链全都没有画面（或压根没抓到），
        // 自动换同 ID 的相反形态再试一次，覆盖「短链跳到 video 但内容是实况图」。
        let pages = Self.pageVariants(page)
        var lastFailure: Error = Failure(message: "没找到可下载的视频。")

        // 超时放宽：真机实测抖音详情接口通常 7-10 秒返回，但慢网络 / 首次生成
        // uifid 指纹时可能拖到 30 秒以上；25 秒会把偶发慢响应误判成失败。
        for (index, p) in pages.enumerated() {
            do {
                Self.diag("第 \(index + 1) 轮加载 \(p)")
                let media = try Self.awaitOnMain(timeout: index == 0 ? 45 : 30,
                                                 graceUntil: { [weak self] in self?.captchaGraceUntil }) { done in
                    self.loadAndCapture(p, completion: done)
                }
                guard !media.urls.isEmpty || !media.stillImageURLs.isEmpty else {
                    throw Failure(message: "这条内容没有可下载的视频或图片，请换一条链接。")
                }
                // 秒播放：直链一拿到就交出去，桌面可以先播起来，下载在后面继续。
                // media.urls 已按画质降序排好，第一条就是最清晰的那条视频流。
                if let first = media.urls.first, let direct = URL(string: first) {
                    DispatchQueue.main.async {
                        var headers: [String: String] = [
                            "User-Agent": Self.ua,
                            "Referer": "https://www.douyin.com/",
                            "Accept": "*/*",
                        ]
                        if !self.cookieHeader.isEmpty { headers["Cookie"] = self.cookieHeader }
                        self.onResolved?(direct, headers)
                    }
                }
                Self.diag("第 \(index + 1) 轮截获详情：\(media.urls.count) 条视频候选、\(media.stillImageURLs.count) 张静态图")
                let result = try downloadMedia(media, into: dir)
                Self.diag("下载完成: \(result.lastPathComponent)")
                return result
            } catch {
                lastFailure = error
                Self.diag("第 \(index + 1) 轮失败: \(error.localizedDescription) 页面状态: \(pageState.map { "url=\($0.url) title=\($0.title)" } ?? "无心跳")")
                // 换形态前拆掉上一轮 webView（内部统一回主线程，后台线程调用也安全）
                cleanupWebView()
                if index == 0 && pages.count > 1 {
                    DispatchQueue.main.async { onStage?("换个页面形态再试一次…") }
                }
            }
        }
        // 超时类失败用探针还原页面卡在哪一步，给用户能看懂的线索
        if let f = lastFailure as? Failure, f.isTimeout, let state = pageState {
            var message = f.message
            let title = state.title
            if title.contains("验证") || title.lowercased().contains("verify") {
                message = "抖音要安全验证（页面标题「\(title)」），可能抓取太频繁了。"
                    + "请过几分钟再试一次；还不行就先在 Safari 打开 douyin.com 一次再回来贴链接。"
            } else if !title.isEmpty {
                message += "（页面卡在「\(title)」）"
            }
            throw Failure(message: message)
        }
        // F5.6：详情接口没抓到（图文 note 页常不发详情），但 SSR 页面里捞到了目标封面大图。
        // 旧版在这里拒绝，用户做不成壁纸；现在退而用封面图做静态壁纸。
        //
        // **必须按 aweme_id 锁死**（2026-12-10 事故：贴「蜘蛛侠」，导入的却是别人的画面）。
        // 页面上 douyinpic 的大图不止目标这一条 —— 还有站点头像、话题封面、推荐位。
        // 只要有一张能对上目标 id，就只用「能对上」的那些；一张都对不上就直接失败，
        // 绝不退化成「挑最大的那张」——那正是下错视频的路径。
        let wanted = Self.awemeID(from: page) ?? ""
        let allCovers = ssrCandidates.filter { $0.kind == "image" && max($0.w, $0.h) > 300 }
        let lockedCovers = wanted.isEmpty ? [] : allCovers.filter { $0.awemeID == wanted }
        Self.diag("SSR 封面：共 \(allCovers.count) 张，能对上目标 id 的 \(lockedCovers.count) 张")
        if !allCovers.isEmpty && lockedCovers.isEmpty {
            Self.diag("SSR 封面没有一张能对上目标 \(wanted.isEmpty ? "(无目标id)" : wanted)，拒绝兜底")
            // 用户看到「加载失败」是必须的，但必须让他知道**不是他的链接有问题**，
            // 而且绝不能悄悄换一张别人的图顶上（2026-12-10 用户明确反馈过这件事）。
            throw Failure(message: "这条内容的接口没返回数据，页面上也找不到能确认属于它的原图。"
                + "为了不给你下错视频，这里不会拿别的图顶上。请稍后重试，或换一条链接。")
        }
        let covers = lockedCovers.sorted { ($0.w * $0.h) > ($1.w * $1.h) }
        if let cover = covers.first {
            Self.diag("两轮都没抓到详情，改用 SSR 封面图（\(cover.w)×\(cover.h)）做静态壁纸")
            DispatchQueue.main.async { onStage?("正在下载图片…") }
            do {
                let result = try Self.downloadStillImage([cover.url], title: Self.pageTitle(from: page),
                                                         ua: Self.ua, cookie: cookieHeader, into: dir)
                Self.diag("SSR 封面图下载完成: \(result.lastPathComponent)")
                return result
            } catch {
                Self.diag("SSR 封面图下载失败: \(error.localizedDescription)")
                throw Failure(message: "这条是图片内容，但封面图下载失败了，请重试一次。")
            }
        }
        throw lastFailure
    }

    /// 从链接路径里抠出 19 位 aweme_id（不取 query，避免把 web_id 之类参数误认成视频 ID）。
    static func awemeID(from link: String) -> String? {
        guard let c = URLComponents(string: link),
              let r = c.path.range(of: #"\d{19}"#, options: .regularExpression) else { return nil }
        return String(c.path[r])
    }

    /// 两个形态的尝试顺序：**`/video/` 优先，`/note/` 殿后**。
    ///
    /// 为什么不按原页面优先：note 页（图文笔记）经常压根不发详情接口——
    /// 2026-12-09 实测一条图文分享链接，note 页加载完成后心跳正常但一个字段都不来，
    /// 白等到 45 秒超时才换形态；换到同 ID 的 `/video/` 页后 28 秒就截到了
    /// 2 条候选 + 6 张静态图。而 video 页对纯图文一样会返回 `images[]`，
    /// 所以「图文」和「视频」都能从 video 页拿，没理由先耗在 note 页上。
    ///
    /// 实况图（live photo）的数据确实只在 note 页的 `image_post_info` 里，
    /// 所以 note 页仍然保留为兜底——video 页拿不到画面时会自动走到它。
    static func pageVariants(_ page: String) -> [String] {
        guard var c = URLComponents(string: page),
              let host = c.host?.lowercased(), host.contains("douyin.com"),
              let id = awemeID(from: page) else {
            return [page]
        }
        let isNote = c.path.contains("/note/")
        c.path = (isNote ? "/video/" : "/note/") + id
        c.query = nil
        c.fragment = nil
        guard let alt = c.string, alt != page else { return [page] }
        // note 链接：video 页先试；本来就是 video 链接：保持原顺序
        return isNote ? [alt, page] : [page, alt]
    }

    /// 把抖音短链 / 移动分享页收敛成 WKWebView 能稳定截获详情接口的页面。
    /// - `www.douyin.com` 正链（含 `/note/`）**原样保留**：实况图数据就在 note 页，
    ///   改成 video 会拿到背景音乐音频流。
    /// - `v.douyin.com/xxx/` 短链：先跟随 302 拿最终地址，用抖音自己的跳转结果。
    /// - `iesdouyin.com/share/(note|video)/<id>/` 移动页：换成同形态的 PC 页。
    /// 任何一步失败都回退原链接（WKWebView 自己也会跟随 302），不会让入口变窄。
    static func resolvePageURL(_ link: String) -> String {
        guard let url = URL(string: link), let host = url.host?.lowercased() else { return link }
        let isShort = host == "v.douyin.com" || host.hasSuffix(".v.douyin.com")
        let isShare = host.contains("iesdouyin.com")
        guard isShort || isShare else { return link }

        var final = link
        if isShort {
            var req = URLRequest(url: url, timeoutInterval: 12)
            req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
                         + "(KHTML, like Gecko) Version/17.0 Safari/605.1.15",
                         forHTTPHeaderField: "User-Agent")
            let sem = DispatchSemaphore(value: 0)
            var finalURL: URL?
            URLSession.shared.dataTask(with: req) { _, resp, _ in
                finalURL = resp?.url
                sem.signal()
            }.resume()
            _ = sem.wait(timeout: .now() + 12)
            if let resolved = finalURL?.absoluteString { final = resolved }
        }

        if let u = URL(string: final),
           u.host?.lowercased().contains("iesdouyin.com") == true,
           let r = u.path.range(of: #"\d{19}"#, options: .regularExpression) {
            let id = String(u.path[r])
            let kind = (u.path.contains("/note/") || u.path.contains("/slides/")) ? "note" : "video"
            return "https://www.douyin.com/\(kind)/\(id)"
        }
        return final
    }

    // MARK: - WKWebView 加载与拦截

    private func loadAndCapture(_ link: String, completion: @escaping (Media) -> Void) {
        captured = nil
        pageState = nil
        ssrCandidates = []

        let config = WKWebViewConfiguration()
        let cc = WKUserContentController()
        cc.add(self, name: handlerName)
        cc.add(self, name: probeName)
        cc.add(self, name: ssrName)
        cc.add(self, name: captchaName)
        captchaShown = false
        captchaGraceUntil = nil

        // 目标内容的 aweme_id：用于把「当前这条」和「推荐流里别人那条」严格区分开。
        // 2026-11-16 的真机事故：图文笔记（note 页）不发 aweme/detail 接口，
        // 旧的 grab() 拿不到 detail 就退而抓 aweme_list[0]——那是 related 推荐流的
        // 第一条（别人的视频），于是用户贴「天使壁纸」却下载成「紫黑礼服女孩」。
        // 现在：aweme_detail 必须字段齐全且 aweme_id 对得上才放行，其余一律不认。
        let wantedID = Self.awemeID(from: link) ?? ""
        // aweme_id 是纯数字，安全当 JS 字符串字面量用（非数字则退化成空，交给页面标题判定）
        let wantedJS = wantedID.range(of: #"^\d+$"#, options: .regularExpression) != nil
            ? "\"\(wantedID)\"" : "\"\""
        Self.diag("目标 aweme_id = \(wantedID.isEmpty ? "(无)" : wantedID)")

        // 这段脚本在页面任何 JS 之前运行，hook fetch 和 XHR，
        // 但只放行「响应 JSON 里确实带目标 aweme_id 的 aweme_detail」，
        // 避免把推荐流 / 无关请求的视频误当成目标内容。
        let js = """
        (function () {
          var WANTED = \(wantedJS);
          function matches(d) {
            if (!d || !(d.video || d.image_post_info || d.images)) return false;
            if (!WANTED) return true;
            var id = String(d.aweme_id || '');
            if (id === WANTED) return true;
            // 极少数详情接口会把 id 放在这些别名里，都认
            var alt = String(d.item_id || d.group_id || (d.stat && d.stat.aweme_id) || '');
            return alt === WANTED;
          }
          function grab(text, url) {
            if (!text || text.length < 200) return;
            var obj;
            try { obj = JSON.parse(text); } catch (e) { return; }
            // 只认真正的详情接口数据；绝不用 aweme_list[0]（那是推荐流，是别人的视频）
            var d = obj && obj.aweme_detail;
            if (!d && obj && obj.data && obj.data.aweme_detail) d = obj.data.aweme_detail;
            if (!matches(d)) return;
            try {
              window.webkit.messageHandlers.__vwDetail.postMessage(JSON.stringify({ url: url, detail: d }));
            } catch (e) {}
          }

          // 从 SSR 页面里直接捞目标内容的素材直链。
          // 图文笔记（/note/）不发详情接口，但页面 HTML 里嵌着 <img>/<video>，
          // 用 aweme_id 或页面标题能锁定目标这条，取其原图 / 封面作为静态壁纸兜底。
          //
          // **为什么要逐张标 id**：2026-12-10 用户贴「蜘蛛侠」的链接，导进来的却是
          // 另一条视频的画面。原因是这里只按「douyinpic.com + 大图」收图，
          // 而页面上还有站点头像、话题封面、推荐位大图 —— 全是 douyinpic 的大图。
          // 现在每张图都尽量带上它属于哪个 aweme_id，原生层只认能对上目标的那张。
          //
          // id 从三个地方找，越靠前越可信：
          //   ① URL 路径里的 19 位数字（aweme_images / <19位id>/… 这种形态）
          //   ② 图片所在节点的 data-* 属性、或最近祖先容器上的 id
          //   ③ 页面全局的 SSR 数据（window._ROUTER_DATA / RENDER_DATA）
          function pickID(s, node) {
            try {
              var m = String(s).match(/[\\/_-](\\d{19})[\\/_.-]/);
              if (m) return m[1];
              var el = node;
              for (var k = 0; el && k < 6; k++, el = el.parentElement) {
                if (el.id && /^\\d{19}$/.test(el.id)) return el.id;
                var attrs = ['data-aweme-id', 'data-id', 'data-e2e-aweme-id'];
                for (var a = 0; a < attrs.length; a++) {
                  var v = el.getAttribute && el.getAttribute(attrs[a]);
                  if (v && /^\\d{19}$/.test(v)) return v;
                }
              }
              // 全页兜底：整页只有一条内容时，SSR 数据里的 id 就是它
              var raw = window._ROUTER_DATA || window.RENDER_DATA || null;
              if (raw && typeof raw === 'object') {
                var txt = JSON.stringify(raw);
                var all = txt.match(/\\d{19}/g) || [];
                var uniq = [];
                for (var q = 0; q < all.length && uniq.length < 2; q++)
                  if (uniq.indexOf(all[q]) < 0) uniq.push(all[q]);
                // 只有唯一一个 19 位 id 时才敢用；多个就无法判断，宁可返回空
                if (uniq.length === 1) return uniq[0];
              }
            } catch (e) {}
            return '';
          }
          function harvestSSR() {
            try {
              var out = [];
              var imgs = document.querySelectorAll('img');
              for (var i = 0; i < imgs.length && out.length < 12; i++) {
                var s = imgs[i].currentSrc || imgs[i].src || '';
                if (s.indexOf('aweme_images') >= 0 || s.indexOf('PackSourceEnum_AWEME_DETAIL') >= 0 ||
                    (s.indexOf('douyinpic.com') >= 0 && (imgs[i].naturalWidth||0) > 400)) {
                  out.push({ kind: 'image', w: imgs[i].naturalWidth||0, h: imgs[i].naturalHeight||0,
                             url: s, id: pickID(s, imgs[i]) });
                }
              }
              var vids = document.querySelectorAll('video');
              for (var j = 0; j < vids.length && out.length < 20; j++) {
                var vs = vids[j].currentSrc || vids[j].src || '';
                if (vs.indexOf('http') === 0 && vs.indexOf('blob:') !== 0)
                  out.push({ kind: 'video', w: vids[j].videoWidth||0, h: vids[j].videoHeight||0,
                             url: vs, id: pickID(vs, vids[j]) });
              }
              if (out.length) window.webkit.messageHandlers.__vwSSR.postMessage(JSON.stringify(out));
            } catch (e) {}
          }
          window.addEventListener('load', function () { setTimeout(harvestSSR, 4000); });
          // 页面加载完再补一发，有些 SSR 图片是懒加载插入的
          setTimeout(harvestSSR, 9000);

          var origFetch = window.fetch;
          window.fetch = function () {
            var args = arguments;
            var u = typeof args[0] === 'string' ? args[0] : (args[0] && args[0].url) || '';
            return origFetch.apply(this, args).then(function (resp) {
              try { resp.clone().text().then(function (t) { grab(t, u); }).catch(function () {}); } catch (e) {}
              return resp;
            });
          };

          var origOpen = XMLHttpRequest.prototype.open;
          var origSend = XMLHttpRequest.prototype.send;
          XMLHttpRequest.prototype.open = function (m, u) {
            this.__vwUrl = u;
            return origOpen.apply(this, arguments);
          };
          XMLHttpRequest.prototype.send = function () {
            var self = this;
            this.addEventListener('load', function () {
              try { grab(self.responseText, self.__vwUrl || ''); } catch (e) {}
            });
            return origSend.apply(this, arguments);
          };

          // 心跳探针：每 3 秒回报当前 URL + 页面标题。
          // 原生层靠它区分「页面在慢加载」/「跳到验证页」/「JS 被系统节流冻住」，
          // 超时时把页面状态带回错误信息，不再只给一句笼统的「超时」。
          // 安全验证页检测：抖音对部分网络出口 IP 会弹滑块 / 短信验证，
          // 这种页面不发详情接口，抓取必然超时。过去窗口是全透明的，
          // 用户根本不知道发生了什么、也没法手动过验证。这里检测到就上报，
          // 让原生层把窗口显示出来交还给用户。
          function looksLikeCaptcha() {
            var u = (location.href || '').toLowerCase();
            var t = document.title || '';
            // URL 命中verify/captcha 基本可确定；title 则要求明确的验证字样，
            // 避免正常视频标题里恰好带个「验证」二字就误判。
            // 注意：抖音每个页面都会挂一个 rmc-nocaptcha（NoCaptcha=被动检测，
            // 不需要用户操作）的 iframe，绝不能把它当验证页，否则每条链接都误判。
            if (u.indexOf('/verify') >= 0 || u.indexOf('/captcha') >= 0) return true;
            if (t.indexOf('安全验证') >= 0 || t.indexOf('验证码') >= 0 ||
                t.indexOf('滑动验证') >= 0 || t.toLowerCase().indexOf('verify') >= 0) return true;
            // 只认真正需要用户手动滑/点的验证容器；排除 nocaptcha / 被动检测组件。
            var sels = ['#captcha_container', '.captcha-verify', '.captcha_verify',
                        '.slide-verify', '.geetest_slider', '.sm-slide-verify'];
            for (var i = 0; i < sels.length; i++) {
              try { if (document.querySelector(sels[i])) return true; } catch (e) {}
            }
            return false;
          }
          window.__vwProbeT0 = Date.now();
          window.__vwHB = setInterval(function () {
            try {
              window.webkit.messageHandlers.__vwProbe.postMessage(
                JSON.stringify({ u: location.href, t: document.title || '' }));
              if (!window.__vwCaptchaSent && looksLikeCaptcha()) {
                window.__vwCaptchaSent = true;
                window.webkit.messageHandlers.__vwCaptcha.postMessage(
                  JSON.stringify({ u: location.href, t: document.title || '' }));
              }
            } catch (e) {}
          }, 3000);
        })();
        """
        cc.addUserScript(WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        config.userContentController = cc

        let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800), configuration: config)
        wv.navigationDelegate = self
        // 桌面版 UA：让抖音走 PC 页面，详情接口才会返回 play_addr
        wv.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
            + "(KHTML, like Gecko) Version/17.0 Safari/605.1.15"
        self.webView = wv

        // 平时是透明窗口，不打扰用户；一旦抖音弹安全验证，就把它显示到屏幕中央，
        // 让用户亲自过验证（滑块/短信）。所以窗口必须有标题栏、能成为 key window，
        // 否则用户看不到也点不了验证控件，只能干等到超时——这正是「我能过、别人过不了」
        // 的环境差异根源：别人的出口 IP 被要求验证，而我们这边没有。
        let win = NSWindow(contentRect: NSRect(x: -3000, y: -3000, width: 1200, height: 800),
                           styleMask: [.titled, .closable, .miniaturizable],
                           backing: .buffered, defer: false)
        win.title = "Dòng · 抖音安全验证"
        win.alphaValue = 0
        win.contentView = wv
        win.orderFront(nil)
        self.hostWindow = win

        // 把 completion 存起来，收到合法详情后由 messageHandler 触发
        self.pendingCompletion = completion
        guard let url = URL(string: link) else {
            completion(Media(title: "", urls: [], isLivePhoto: false, stillImageURLs: []))
            return
        }
        wv.load(URLRequest(url: url, timeoutInterval: 30))
    }

    private var pendingCompletion: ((Media) -> Void)?

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        // 换形态重试时，上一轮 webView 可能有迟到的消息；只认当前这一个
        guard message.webView === webView else { return }

        // 抖音弹安全验证：把原来透明的窗口显示到屏幕中央，交还给用户手动过验证。
        // 所有 NSWindow / NSApp 操作必须在主线程（F5.1 崩溃教训），这里统一派发。
        if message.name == captchaName {
            guard !captchaShown else { return }
            captchaShown = true
            // 给用户 2 分钟过验证；过了这段时间还没过就按超时处理，不会无限等
            captchaGraceUntil = Date().addingTimeInterval(120)
            Self.diag("检测到安全验证页，显示窗口请用户手动验证（宽限 120s）")
            let win = hostWindow
            DispatchQueue.main.async { [weak self] in
                guard let win else { return }
                win.center()
                win.level = .floating
                win.alphaValue = 1
                win.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
                self?.onStage?("抖音需要安全验证：请在弹出的窗口里完成验证，会自动继续…")
            }
            return
        }

        if message.name == ssrName {
            if let raw = message.body as? String,
               let data = raw.data(using: .utf8),
               let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                let items = arr.compactMap { o -> (kind: String, w: Int, h: Int, url: String, awemeID: String)? in
                    guard let k = o["kind"] as? String, let u = o["url"] as? String else { return nil }
                    return (k, o["w"] as? Int ?? 0, o["h"] as? Int ?? 0, u, o["id"] as? String ?? "")
                }
                let withID = items.filter { !$0.awemeID.isEmpty }.count
                Self.diag("SSR 素材 \(items.count) 条（\(withID) 条带 aweme_id）: "
                    + items.map { "\($0.kind)\($0.w)x\($0.h)@\($0.awemeID.isEmpty ? "?" : $0.awemeID.suffix(4))" }
                        .joined(separator: ", "))
                self.ssrCandidates = items
            }
            return
        }

        if message.name == probeName {
            if let raw = message.body as? String,
               let data = raw.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let u = obj["u"] as? String {
                let t = (obj["t"] as? String) ?? ""
                if pageState?.title != t || pageState?.url != u {
                    Self.diag("页面心跳: title=\(t.isEmpty ? "(空)" : t) url=\(u)")
                }
                pageState = (url: u, title: t)
            }
            return
        }

        guard message.name == handlerName,
              let raw = message.body as? String,
              let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let detail = obj["detail"] as? [String: Any],
              let media = Self.parse(detail),
              (!media.urls.isEmpty || !media.stillImageURLs.isEmpty) else { return }

        // 留下页面此刻的 cookie，下载直链时要带 Referer + Cookie
        webView?.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            let pairs = cookies.filter { $0.domain.contains("douyin") || $0.domain.contains("snssdk") }
                .map { "\($0.name)=\($0.value)" }
            self?.cookieHeader = pairs.joined(separator: "; ")
            DispatchQueue.main.async {
                guard let self, let done = self.pendingCompletion else { return }
                self.pendingCompletion = nil
                self.captured = media
                done(media)
            }
        }
    }

    /// 拦掉一切「不是网页」的跳转。
    ///
    /// 抖音页面里到处是唤起客户端的私有协议（`snssdk1128://`、`bilibrowser://`…）。
    /// 不拦的话，WKWebView 会把这些交给系统去「找能打开的 App」，
    /// 找不到就弹「未设定用来打开 URL … 的应用程序」——用户每次加壁纸都被打断一次
    /// （2026-12-10 用户反馈）。我们是来偷偷拿视频直链的，不需要任何跳转，一律 cancel。
    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let url = navigationAction.request.url
        let scheme = (url?.scheme ?? "").lowercased()
        // 只放行 http / https / about（about:blank 是 WebView 初始状态）
        if ["http", "https", "about"].contains(scheme) {
            decisionHandler(.allow)
        } else {
            Self.diag("拦掉非网页跳转: \(url?.absoluteString.prefix(80) ?? "nil")")
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Self.diag("页面加载失败: \(error.localizedDescription)")
        finishEmpty()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Self.diag("页面预加载失败: \(error.localizedDescription)")
        finishEmpty()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Self.diag("页面加载完成: \(webView.url?.absoluteString ?? "?")")
    }

    private func finishEmpty() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let done = self.pendingCompletion else { return }
            self.pendingCompletion = nil
            done(Media(title: "", urls: [], isLivePhoto: false, stillImageURLs: []))
        }
    }

    /// WKWebView 的视图层级操作（removeFromSuperview / orderOut）必须在主线程。
    /// GUI 里 `importLink(_:background:)` 是在后台队列调 fetch 的，若在这里直接拆视图，
    /// WebKit 内部的 WKWindowVisibilityObserver 会触发 EXC_BREAKPOINT 把进程 trap 掉
    /// （2026-11-15 真机崩溃栈已确认）。所以统一派发回主线程。
    ///
    /// 这里刻意只捕获局部强引用的 wv/win/name，不捕获 self：
    /// fetch 结束后 self 可能已被释放，捕获局部对象能保证主线程 block 执行时
    /// 「断开 messageHandler → self 强引用」这一步一定发生，不会留下循环引用。
    private func cleanupWebView() {
        let wv = webView
        let win = hostWindow
        let name = handlerName
        let probe = probeName
        let ssr = ssrName
        let captcha = captchaName
        webView = nil
        hostWindow = nil
        pendingCompletion = nil

        let work = {
            wv?.configuration.userContentController.removeScriptMessageHandler(forName: name)
            wv?.configuration.userContentController.removeScriptMessageHandler(forName: probe)
            wv?.configuration.userContentController.removeScriptMessageHandler(forName: ssr)
            wv?.configuration.userContentController.removeScriptMessageHandler(forName: captcha)
            wv?.stopLoading()
            wv?.removeFromSuperview()
            win?.orderOut(nil)
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    // MARK: - 解析详情 JSON

    private static func parse(_ detail: [String: Any]) -> Media? {
        let title = (detail["desc"] as? String ?? "抖音视频")
            .replacingOccurrences(of: "\n", with: " ")
        var urls: [String] = []
        var isLive = false
        var stills: [(url: String, pixels: Double, order: Int)] = []
        var stillSeq = 0

        if let video = detail["video"] as? [String: Any] {
            collect(video, into: &urls)
        }
        // 图片列表在不同版本里挂在不同字段，两个都试：
        // 老版 aweme_detail.images[]，新版 aweme_detail.image_post_info.images[]
        func harvestImages(_ images: [[String: Any]]) {
            for image in images {
                // 实况图：带 video 字段的那几张有几秒 MP4 —— 优先做成动态壁纸
                if let video = image["video"] as? [String: Any] {
                    let before = urls.count
                    collect(video, into: &urls)
                    if urls.count > before { isLive = true }
                }
                // F5.6 纯静态图：images[].url_list / download_url_list 是高清原图直链。
                // 没有视频轨时用它做静态壁纸。按 width×height 打分，挑最大那张。
                let w = (image["width"] as? NSNumber)?.doubleValue ?? 0
                let h = (image["height"] as? NSNumber)?.doubleValue ?? 0
                let pixels = w * h
                for key in ["url_list", "download_url_list"] {
                    guard let list = image[key] as? [String] else { continue }
                    for u in list where u.hasPrefix("http") {
                        stills.append((u, pixels, stillSeq)); stillSeq += 1
                    }
                }
            }
        }
        if let direct = detail["images"] as? [[String: Any]] { harvestImages(direct) }
        if let info = detail["image_post_info"] as? [String: Any],
           let nested = info["images"] as? [[String: Any]] { harvestImages(nested) }

        // 同一条直链可能在多个字段里重复出现，去重但保序
        var seen = Set<String>()
        urls = urls.filter { seen.insert($0).inserted }
        // 静态图按分辨率降序、去重。download_url_list 常带水印，排在 url_list 之后：
        // 同分辨率时靠「先 url_list 后 download」的原始顺序保证无水印优先。
        var seenStill = Set<String>()
        let stillURLs = stills
            .sorted { $0.pixels == $1.pixels ? $0.order < $1.order : $0.pixels > $1.pixels }
            .compactMap { seenStill.insert($0.url).inserted ? $0.url : nil }
        return Media(title: title, urls: urls, isLivePhoto: isLive, stillImageURLs: stillURLs)
    }

    private static func collect(_ video: [String: Any], into urls: inout [String]) {
        var cands: [ScoredURL] = []
        var seq = 0

        func num(_ v: Any?) -> Double {
            if let n = v as? NSNumber { return n.doubleValue }
            if let s = v as? String { return Double(s) ?? 0 }
            return 0
        }
        func add(_ addr: Any?, score: Double) {
            guard let a = addr as? [String: Any], let list = a["url_list"] as? [String] else { return }
            for u in list where u.hasPrefix("http") {
                cands.append(ScoredURL(url: u, score: score, order: seq)); seq += 1
            }
        }

        // 默认档 play_addr：它自己的 width/height 才是真实下载分辨率，
        // video 顶层的 width/height 只是「源片标称值」（实测可能标称 3840×2160 但实际只给 1024×576），
        // 绝不能用标称值给它打分，否则会把低清流误排到第一。
        let defAddr = video["play_addr"] as? [String: Any]
        let dw = num(defAddr?["width"]), dh = num(defAddr?["height"])
        let defaultScore = (dw > 0 && dh > 0) ? dw * dh : -2

        // 真正的多档位列表是 bit_rate（不是 bitrate_info！字段名写错过一次，导致漏掉 4K 档）。
        // 每档的真实分辨率写在它自己的 play_addr.width/height 里，不是档位字典顶层。
        // 评分：以像素数为主；同分辨率再叠加码率做微弱的二级区分；再轻推 h264 以利兼容。
        if let bitrates = video["bit_rate"] as? [[String: Any]] {
            for b in bitrates {
                guard let pa = b["play_addr"] as? [String: Any] else { continue }
                let w = num(pa["width"]), h = num(pa["height"])
                let pixels = w * h
                let bitrate = num(b["bit_rate"])          // bps，例如 7174200
                let fps = num(b["FPS"])
                // 主分 = 像素数；码率换算到「等效像素」量级做次级区分（7M bps ≈ +0.7M 分）
                let score = pixels + bitrate / 10_000_000.0 * 1_000_000 + fps
                add(pa, score: score)
            }
        }
        // 默认档（play_addr / play_addr_h264）：按它自己的真实分辨率打分
        add(video["play_addr"], score: defaultScore)
        add(video["play_addr_h264"], score: defaultScore)
        // download_addr 通常带水印，永远垫底兜底
        add(video["download_addr"], score: -1)

        // 按画质分降序；同分保持原始顺序（稳定）。去重在 parse() 里做。
        let sorted = cands.sorted { $0.score == $1.score ? $0.order < $1.order : $0.score > $1.score }
        urls.append(contentsOf: sorted.map { $0.url })
        diag("collect 候选 \(sorted.count) 条，最高分 \(sorted.first?.score ?? 0)")
    }

    // MARK: - 下载直链

    /// F5.6：统一下载入口。优先视频/实况图；若 url_list 里全是音频（纯图文笔记的
    /// video.play_addr 其实指向背景音乐），downloadVideo 会失败，此时回退到
    /// images[].url_list 的高清静态图，做成静态壁纸——不再让纯图文笔记失败。
    private func downloadMedia(_ media: Media, into dir: URL) throws -> URL {
        if !media.urls.isEmpty {
            DispatchQueue.main.async { [weak self] in
                self?.onStage?(media.isLivePhoto ? "正在下载实况视频…" : "正在下载视频…")
            }
            do {
                return try download(media, into: dir)
            } catch {
                Self.diag("视频下载失败（\(error.localizedDescription)），尝试静态图兜底")
                if media.stillImageURLs.isEmpty { throw error }
            }
        }
        guard !media.stillImageURLs.isEmpty else {
            throw Failure(message: "这条内容没有可下载的视频或图片，请换一条链接。")
        }
        DispatchQueue.main.async { [weak self] in self?.onStage?("正在下载图片…") }
        Self.diag("改用 \(media.stillImageURLs.count) 张静态图做壁纸")
        return try Self.downloadStillImage(media.stillImageURLs, title: media.title,
                                           ua: Self.ua, cookie: cookieHeader, into: dir)
    }

    private func download(_ media: Media, into dir: URL) throws -> URL {
        guard !media.urls.isEmpty else {
            throw Failure(message: "这条内容没有可下载的视频：如果是纯图片笔记（没有实况动画），请换一条视频。")
        }
        let name = Self.safeFileName(media.title)
        let dest = dir.appendingPathComponent(name + ".mp4")
        return try Self.downloadVideo(from: media.urls, ua: Self.ua, cookie: cookieHeader,
                                      into: dir, dest: dest,
                                      progress: { [weak self] p in self?.onProgress?(p) })
    }

    /// F5.6：把纯图文笔记的静态图下载成本地图片文件。
    /// 返回的文件名带 .webp 扩展名——下游 pumpImport 靠扩展名识别图片，
    /// 走 Transcoder.importStillImage 做成 2 秒静止壁纸（不会再当视频转码）。
    /// 逐个候选尝试：抖音的 url_list 也可能带签名过期的地址，取第一个成功且体积合理的。
    static func downloadStillImage(_ urls: [String], title: String, ua: String,
                                   cookie: String, into dir: URL) throws -> URL {
        var lastError = ""
        let fm = FileManager.default
        for (index, raw) in urls.enumerated() {
            guard let url = URL(string: raw) else { continue }
            var req = URLRequest(url: url)
            req.setValue(ua, forHTTPHeaderField: "User-Agent")
            req.setValue("https://www.douyin.com/", forHTTPHeaderField: "Referer")
            if !cookie.isEmpty { req.setValue(cookie, forHTTPHeaderField: "Cookie") }

            let sem = DispatchSemaphore(value: 0)
            var gotData: Data?
            var gotResp: URLResponse?
            URLSession.shared.dataTask(with: req) { d, r, e in
                if let e { lastError = e.localizedDescription }
                gotData = d; gotResp = r; sem.signal()
            }.resume()
            _ = sem.wait(timeout: .now() + 45)

            let status = (gotResp as? HTTPURLResponse)?.statusCode ?? 0
            let size = gotData?.count ?? 0
            guard let bytes = gotData, status == 200, size > 3_000 else {
                lastError = "图片地址返回 \(status) / \(size) 字节"
                continue
            }
            // 必须能被 ImageIO 解码才算有效图片（排除错误页 HTML / 音频文件）
            guard let src = CGImageSourceCreateWithData(bytes as CFData, nil),
                  let type = CGImageSourceGetType(src),
                  UTType(type as String)?.conforms(to: .image) == true else {
                lastError = "地址返回的不是有效图片"
                continue
            }
            let ext = imageExtension(for: type as String)
            let name = safeFileName(title)
            let dest = dir.appendingPathComponent("\(name).\(ext)")
            do {
                try? fm.removeItem(at: dest)
                try bytes.write(to: dest)
                diag("静态图下载成功: \(dest.lastPathComponent) \(bytes.count) 字节（候选 \(index + 1)）")
                return dest
            } catch {
                lastError = "候选[\(index)] 异常: \(error.localizedDescription)"
                Self.diag("下载异常: \(lastError)")
            }
        }
        throw Failure(message: lastError.isEmpty ? "图片下载失败，请重试。" : "图片下载失败：\(lastError)")
    }

    /// 把 ImageIO 的 UTI 转成用作文件扩展名的字符串。
    private static func imageExtension(for uti: String) -> String {
        let u = uti.lowercased()
        if u.contains("jpeg") { return "jpg" }
        if u.contains("png") { return "png" }
        if u.contains("heic") { return "heic" }
        if u.contains("tiff") { return "tiff" }
        if u.contains("gif") { return "gif" }
        return "webp"   // 抖音 images[].url_list 默认就是 webp
    }

    /// 从候选直链里挑出第一个**真正带画面**的文件。
    /// 抖音详情接口的 url_list 会混入音频 CDN / 错误页（实测有一条返回 649KB 纯 MP3，
    /// 被当成 MP4 存下后 ffmpeg 找不到画面、整条导入失败），只看 HTTP 200 + 体积不够。
    /// 抽成 static 是为了能用本地 HTTP server 精确单测「跳过音频、选中真视频」。
    static func downloadVideo(from urls: [String], ua: String, cookie: String,
                              into dir: URL, dest: URL,
                              progress: ((Double) -> Void)? = nil) throws -> URL {
        var lastError = ""
        var skipped = 0
        var uncertain = 0
        let fm = FileManager.default
        let total = max(urls.count, 1)

        for (index, raw) in urls.enumerated() {
            guard let url = URL(string: raw) else { continue }
            var req = URLRequest(url: url)
            req.setValue(ua, forHTTPHeaderField: "User-Agent")
            req.setValue("https://www.douyin.com/", forHTTPHeaderField: "Referer")
            if !cookie.isEmpty { req.setValue(cookie, forHTTPHeaderField: "Cookie") }

            do {
                // 用 downloadTask 而不是 dataTask：一能拿到真实字节进度（菜单栏果冻靠它填色），
                // 二不再把几十上百 MB 的壁纸整个读进内存。
                let (tmp, status) = try fetchToFile(req) { p in
                    progress?((Double(index) + p) / Double(total))
                }
                defer { try? fm.removeItem(at: tmp) }

                let size = (try? fm.attributesOfItem(atPath: tmp.path))?[.size] as? Int64 ?? 0
                Self.diag("候选[\(index)] status=\(status) size=\(size) host=\(url.host ?? "?")")
                if index < 3 { Self.diag("直链样本[\(index)]: \(raw.prefix(400))") }
                // 阈值放宽：实况图的短视频可能只有几十 KB，不能再靠体积判断是不是视频。
                guard status == 200, size > 8_000 else {
                    skipped += 1
                    lastError = "候选[\(index)] HTTP \(status) 体积 \(size)"
                    Self.diag("跳过: \(lastError)")
                    continue
                }
                let verdict = videoTrackVerdict(tmp)
                Self.diag("候选[\(index)] 轨道判定 = \(verdict)")
                switch verdict {
                case .noVideo:
                    // 确定没有画面：纯音频流（图文笔记配乐）/ 错误页，跳过。
                    skipped += 1
                    lastError = "候选[\(index)] 无视频轨（\(size) 字节）"
                    Self.diag("跳过: \(lastError)")
                    continue
                case .unknown:
                    // **不知道**有没有画面 ≠ 没有画面。
                    // 上一版把这种情况当「无视频轨」跳过，于是一次 loadTracks 抖动
                    // 就能让整条导入误报成「纯图文笔记」（2026-12-10 用户实测）。
                    // 现在放行并采用它，后面的转码（ffmpeg）才是最终裁判：
                    // 真有画面就正常入库；真是纯音频，转码会明确失败，不会静默出错。
                    uncertain += 1
                    Self.diag("候选[\(index)] 轨道未知，放行交给转码裁决（\(size) 字节）")
                case .hasVideo:
                    break
                }
                try? fm.removeItem(at: dest)
                try fm.moveItem(at: tmp, to: dest)
                progress?(1)
                return dest
            } catch {
                lastError = error.localizedDescription
            }
        }
        // 所有直链都只有音频没有画面 = 纯图文笔记（图片配乐），本就做不成动态壁纸。
        // 给明确指引，别只丢一句技术化的「跳过 N 条音频」，用户看不懂也没法处置。
        if skipped > 0 {
            throw Failure(message: "这条是纯图文笔记（图片配背景音乐，画面本身不会动），"
                + "做不成动态壁纸。请换一条会动的视频，或点开几秒会自动播放的实况图再分享。")
        }
        // 有候选但轨道判不出来、且一个都没成：不是「纯图文笔记」，是「读不出来」。
        // 这两件事报同一句话会把排查方向带偏（上次就是这样误判的）。
        if uncertain > 0 {
            throw Failure(message: "下载到文件了，但读不出它有没有画面（\(uncertain) 条候选都没读成功）。"
                + "可能是系统视频组件临时忙不过来，请重试一次；还不行就换一条链接。")
        }
        throw Failure(message: lastError.isEmpty
            ? "拿到视频地址了，但下载失败，可能是链接已过期。"
            : "没找到带画面的视频：\(lastError)")
    }

    /// 文件里到底有没有画面。三态：有 / 没有 / **不知道**。
    enum TrackVerdict {
        case hasVideo
        case noVideo
        /// 加载失败或超时，**不能**当成「没有画面」——这是 2026-12-10 那次
        /// 「45 条候选全被跳过、9MB 真视频也跳」的教训，别再把它折叠成 Bool。
        case unknown
    }

    /// 文件里是否真的存在视频轨。纯音频 / 错误页会返回 false。
    static func hasVideoTrack(_ file: URL) -> Bool {
        if case .hasVideo = videoTrackVerdict(file) { return true }
        return false
    }

    /// 判定文件里的视频轨。**唯一正确的判断入口**，其余地方请调它。
    ///
    /// 不能用 `asset.tracks(withMediaType:)`：这个同步 API 在 macOS 13 起已废弃，
    /// 实际行为是「还没异步加载完就返回空数组」，于是每一段真实视频都被判成
    /// 「无视频轨」而跳过 —— 9MB 的清晰视频也被跳，最后误报成「纯图文笔记」
    /// （2026-12-10 用户实测：45 条候选全被跳过，其中不乏 9MB 的真视频）。
    ///
    /// 正确做法是异步 `loadTracks`。这里在后台线程上同步等它（调用方本来就在
    /// 后台队列，阻塞一下没有问题），超时 20 秒防止卡死。
    ///
    /// 超时给 20 秒而不是原来的 8 秒：这段等待只发生在**下载已经结束、文件已在本地**
    /// 之后，纯读磁盘解析，正常几十毫秒就回来；8 秒在磁盘繁忙 / 文件刚落地时
    /// 偶发不够，被截断就会退化成「unknown」，又是一次不必要的放弃。
    static func videoTrackVerdict(_ file: URL) -> TrackVerdict {
        // **先嗅探、再决定用哪个名字去判**。
        //
        // 反过来做过，是错的：先拿原名判，指望它「抛错」再重试。但名字认不出时
        // AVFoundation 既不抛错也不返回，直接挂到超时 —— 返回的是 `.unknown` 而不是 nil，
        // 重试分支永远走不到（2026-12-10 自测实测：无扩展名 20/20 全走满 20s 超时）。
        //
        // 现在就三步：读文件头 → 认出容器 → 用带正确扩展名的临时副本判。
        // 名字本来是对的（.mp4）就别多此一举，直接判。
        let ext = file.pathExtension.lowercased()
        let knownExts: Set<String> = ["mp4", "m4v", "mov", "m4a", "mp3", "aac", "wav",
                                      "webm", "mkv", "flv", "ts", "avi", "hevc"]
        if knownExts.contains(ext) {
            return rawTrackVerdict(file, timeout: 20) ?? .unknown
        }

        guard let kind = sniffContainer(file) else {
            diag("文件头认不出容器格式（可能不是媒体文件）: \(file.lastPathComponent)")
            return .unknown
        }
        let fm = FileManager.default
        let probe = fm.temporaryDirectory
            .appendingPathComponent("vw-probe-\(UUID().uuidString).\(kind)")
        defer { try? fm.removeItem(at: probe) }
        guard (try? fm.copyItem(at: file, to: probe)) != nil else { return .unknown }
        diag("文件头识别为 \(kind)，换扩展名重判: \(file.lastPathComponent)")
        return rawTrackVerdict(probe, timeout: 20) ?? .unknown
    }

    /// 读文件头前 64 字节，判断这是哪种容器。识别不出来返回 nil。
    /// 只认常见的几种；够用就好，别把它写成万能解析器。
    static func sniffContainer(_ file: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? h.close() }
        let head = h.readData(ofLength: 64)
        guard head.count >= 12 else { return nil }

        func bytes(_ r: Range<Int>) -> [UInt8] { Array(head[r]) }
        func ascii(_ r: Range<Int>) -> String { String(decoding: bytes(r), as: UTF8.self) }

        // MP4 / MOV / M4V：第 4~8 字节是 "ftyp"，再看品牌
        if head.count >= 12, ascii(4..<8) == "ftyp" {
            let brand = ascii(8..<12)
            if brand == "qt  " { return "mov" }
            return "mp4"
        }
        // WebM / MKV：开头是 EBML 魔数 1A 45 DF A3
        if bytes(0..<4) == [0x1A, 0x45, 0xDF, 0xA3] { return "webm" }
        // FLV
        if ascii(0..<3) == "FLV" { return "flv" }
        // MPEG-TS：每 188 字节一个 0x47 同步字节
        if head[0] == 0x47 { return "ts" }
        // RIFF 容器（AVI）
        if ascii(0..<4) == "RIFF", head.count >= 12, ascii(8..<12) == "AVI " { return "avi" }
        // 裸音频：ID3 标签的 mp3 / ftyp 之外的 m4a 都已在上面覆盖
        if ascii(0..<3) == "ID3" { return "mp3" }
        return nil
    }

    /// 真正的判定。返回 nil 表示「读不出来」，由调用方决定要不要换扩展名重试。
    ///
    /// **必须用 `Task.detached`，不能用 `Task {}`**：后者继承当前 actor / 执行器，
    /// 当调用方在主线程上阻塞等信号量时，任务被排到主线程 RunLoop 后面永远轮不上，
    /// 双方互等 → 每次都走满超时（2026-12-10 自测实测：20 次全部 20s 超时）。
    /// `Task.detached` 不继承上下文，会拿到自己的线程。
    ///
    /// **不要先问 `isPlayable`**：名字认不出时它也返回 false，于是 `.bin` / 无扩展名
    /// 的文件会被提前判成「没画面」，换扩展名重试永远走不到（自测实测 20/20 误判）。
    /// 只有 `loadTracks` 抛错才等于「这个名字读不了」，才需要重试。
    private static func rawTrackVerdict(_ file: URL, timeout: TimeInterval) -> TrackVerdict? {
        // 用 Box 收结果：信号量保证「写」一定发生在「读」之前。
        final class Box: @unchecked Sendable { var verdict: TrackVerdict? }
        let box = Box()
        let sem = DispatchSemaphore(value: 0)

        Task.detached(priority: .userInitiated) {
            defer { sem.signal() }
            do {
                let tracks = try await AVURLAsset(url: file).loadTracks(withMediaType: .video)
                box.verdict = tracks.isEmpty ? .noVideo : .hasVideo
            } catch {
                diag("loadTracks 抛错（待换扩展名重试）: \(error.localizedDescription) — \(file.lastPathComponent)")
                box.verdict = nil
            }
        }
        if sem.wait(timeout: .now() + timeout) == .timedOut {
            diag("轨道判定 \(Int(timeout))s 超时（按 unknown 处理，不当成无画面）: \(file.lastPathComponent)")
            return .unknown
        }
        return box.verdict
    }

    /// 带进度的文件下载：用 downloadTask + delegate，边下边回报百分比。
    ///
    /// 以前用 `dataTask` 拿整块 Data——既拿不到进度（菜单栏果冻没法填色），
    /// 又把整个壁纸读进内存。换成下载任务后文件直接落临时目录，
    /// 下载完再交给调用方判断有没有视频轨。
    private static func fetchToFile(_ req: URLRequest,
                                    progress: ((Double) -> Void)?) throws -> (URL, Int) {
        let sink = DownloadSink(progress: progress)
        let session = URLSession(configuration: .ephemeral, delegate: sink, delegateQueue: nil)
        let task = session.downloadTask(with: req)
        task.resume()
        _ = sink.sem.wait(timeout: .now() + 180)
        session.finishTasksAndInvalidate()
        if let e = sink.error { throw e }
        guard let file = sink.file else {
            throw Failure(message: "下载没有落盘，可能是链接已过期。")
        }
        return (file, sink.status)
    }

    private static func safeFileName(_ s: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:\"|<>*?\n\r")
        let cleaned = s.components(separatedBy: invalid).joined(separator: "_")
        return String(cleaned.prefix(60)).trimmingCharacters(in: .whitespaces)
    }

    // MARK: - 同步等待异步回调（兼容主线程 / 后台线程）

    /// 在主线程执行 setup 并把回调里的结果同步等回来。
    /// 主线程调用时用 RunLoop 驱动，保证 WKWebView / URLSession 的主线程回调能执行；
    /// 后台线程调用时用信号量，避免阻塞主线程的 UI。
    private static func awaitOnMain<T>(timeout: TimeInterval, graceUntil: (() -> Date?)? = nil,
                                       _ setup: @escaping (@escaping (T) -> Void) -> Void) throws -> T {
        let sem = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var result: T?
        var finished = false

        let finish: (T) -> Void = { value in
            lock.lock()
            if !finished {
                finished = true
                result = value
                sem.signal()
            }
            lock.unlock()
        }
        // 有效截止时间 = 基础超时 与「验证宽限期」取较大者。
        // 用户手动过滑块可能要几十秒，检测到验证页后把 deadline 往后推。
        // 注意 base 必须在进入等待前固定一次；早先每次重算 base 导致 deadline
        // 永远比 now 晚 timeout，后台线程分段等待时会死循环卡住（F5.6 修复）。
        let base = Date().addingTimeInterval(timeout)
        func deadline() -> Date {
            if let grace = graceUntil?(), grace > base { return grace }
            return base
        }

        if Thread.isMainThread {
            setup(finish)
            while Date() < deadline() {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
                lock.lock(); let done = finished; lock.unlock()
                if done { break }
            }
        } else {
            DispatchQueue.main.async { setup(finish) }
            // 分段等待：每 2 秒醒一次重算 deadline，好让验证宽限期生效
            while true {
                let remaining = deadline().timeIntervalSinceNow
                if remaining <= 0 { break }
                if sem.wait(timeout: .now() + min(remaining, 2)) == .success { break }
            }
        }

        lock.lock()
        let done = finished
        let value = result
        lock.unlock()
        guard done, let value else {
            throw Failure(message: "等待抖音页面响应超时，请重试；或把视频存本地拖进 Dòng。", isTimeout: true)
        }
        return value
    }
}

/// 下载进度水槽：`URLSessionDownloadTask` 的 delegate。
///
/// 存在的理由只有两个：
/// 1. 抖音这条路以前用 `dataTask`，拿不到任何字节进度，菜单栏果冻只能干晃；
/// 2. `dataTask` 会把整个文件读进内存，几十上百 MB 的壁纸白白占着。
private final class DownloadSink: NSObject, URLSessionDownloadDelegate {
    private let progress: ((Double) -> Void)?
    let sem = DispatchSemaphore(value: 0)
    private(set) var file: URL?
    private(set) var status = 0
    private(set) var error: Error?

    init(progress: ((Double) -> Void)?) {
        self.progress = progress
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let p = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        DispatchQueue.main.async { [weak self] in self?.progress?(min(1, max(0, p))) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        // 出了这个回调临时文件就会被系统删掉，必须当场搬走。
        //
        // **落盘必须带媒体扩展名**：AVFoundation 按**扩展名**选解析器，
        // 存成 `.bin` 会得到 "Cannot Open" / 空轨道数组 —— 不管文件内容多完整。
        // 2026-12-10 那次「45 条候选全被跳过、9MB 真视频也跳」的真根因就是这里
        // 写死了 `.bin`（改成 downloadTask 时带进来的），跟加载时序一点关系都没有。
        // 优先用 URL 的扩展名；抖音直链大多没有扩展名，就退到 `.mp4`。
        let ext = Self.mediaExtension(for: downloadTask.originalRequest?.url
                                        ?? downloadTask.currentRequest?.url)
        let keep = FileManager.default.temporaryDirectory
            .appendingPathComponent("vw-dl-\(UUID().uuidString).\(ext)")
        try? FileManager.default.copyItem(at: location, to: keep)
        file = keep
    }

    /// 给下载下来的临时文件挑一个 AVFoundation 认识的扩展名。
    /// 只认视频容器；拿不到（抖音直链普遍无扩展名）就默认 mp4。
    private static func mediaExtension(for url: URL?) -> String {
        let known: Set<String> = ["mp4", "m4v", "mov", "m4a", "mp3", "aac", "wav",
                                  "webm", "mkv", "flv", "ts", "m3u8", "hevc"]
        if let e = url?.pathExtension.lowercased(), known.contains(e) { return e }
        return "mp4"
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        self.error = error
        sem.signal()
    }
}
