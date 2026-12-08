import Foundation
import CryptoKit
import Darwin

/// 壁纸库 ↔ 云端 的合并逻辑。
///
/// v2 起身份是「稳定的 asset id」，文件名只是展示名：
/// - 老数据没有 id 时，先从 sync-state / 云端同名条目认领旧 id（`v-文件名`），
///   认不出来才生成 UUID，避免升级后把整库当成新增。
/// - id 写进文件扩展属性；改名、换目录、同步下载都会带着走。
/// - 因此重命名只更新清单里的 name，不再删旧加新。
///
/// 冲突用「谁更新谁赢」：视频看文件 mtime，网页壁纸看 addedAt。
/// 删除会留下墓碑，保留 30 天，免得另一台设备把刚删的又推回来。
enum SyncEngine {

    // MARK: 本地快照

    struct LocalItem {
        var id: String
        var name: String
        var kind: String          // video | web
        var bytes: Int64
        var sha256: String
        var updatedAt: Int64      // ms
        var file: URL?
        var webURL: String?
    }

    struct SyncState: Codable {
        var rev: Int = -1
        /// id -> sha256，用来判断「上次同步时有、现在没了」= 本地删除
        var items: [String: String] = [:]
        /// 校验和缓存：path -> (size, mtime, sha)，避免每次全量重算
        var hashes: [String: CachedHash] = [:]
        /// path -> 稳定 asset id。xattr 丢掉时还有这一层兜底；
        /// 可选是为了兼容老状态文件。
        var assetIDs: [String: String]?
        /// 已经成功上传、但清单还没写成功的条目（id -> sha）。
        /// 443MB 的首传一旦中途断掉，靠它续上，不用从第 1 张重来。
        /// 用可选类型：老的状态文件里没有这个键，合成解码不会因此报错。
        var synced: [String: String]?

        struct CachedHash: Codable {
            var size: Int64
            var mtime: Int64
            var sha: String
        }
    }

    // MARK: 动作

    enum Action {
        case upload(LocalItem)          // 本地有、云端没有或云端旧
        case download(RemoteItem, replacing: String?) // 云端有、本地没有或云端新；改名下载要先下后删旧
        case deleteLocalFile(String)    // 云端墓碑，本地该删
        case renameLocalFile(id: String, from: String, to: String) // 云端改了名，本地跟着改
        case addWebStream(RemoteItem)
        case removeWebStream(String)
    }

    /// 首次进入一个「已有历史」的账号时，本地残留文件不能并进去。
    /// 留在 active 库里迟早会被下一次扫描当成新增上传，所以先挪到隔离区。
    @discardableResult
    private static func quarantineForeignFiles(_ local: [LocalItem],
                                               remoteIDs: Set<String>,
                                               support: URL,
                                               state: inout SyncState,
                                               stateKey: String,
                                               removeWebStream: (String) -> Void) -> [LocalItem] {
        var kept: [LocalItem] = []
        var moved = 0
        var webBackups: [[String: String]] = []
        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let dir = support.appendingPathComponent("quarantine/first-login-\(stamp)", isDirectory: true)
        for item in local {
            if remoteIDs.contains(item.id) { kept.append(item); continue }
            guard let file = item.file, FileManager.default.fileExists(atPath: file.path) else {
                webBackups.append(["id": streamId(item.id), "name": item.name, "url": item.webURL ?? ""])
                removeWebStream(streamId(item.id))
                moved += 1
                continue
            }
            if state.assetIDs == nil { state.assetIDs = [:] }
            state.assetIDs?[file.path] = nil
            state.hashes[file.path] = nil
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let dst = dir.appendingPathComponent(file.lastPathComponent)
            if (try? FileManager.default.moveItem(at: file, to: dst)) != nil { moved += 1 }
        }
        if !webBackups.isEmpty {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let data = try? JSONSerialization.data(withJSONObject: webBackups, options: [.prettyPrinted]) {
                try? data.write(to: dir.appendingPathComponent("webstreams.json"), options: .atomic)
            }
        }
        if moved > 0 {
            saveState(support, state, key: stateKey)
            log(support, "首次登录已有账号：隔离 \(moved) 个本地残留（网页 \(webBackups.count)）到 \(dir.lastPathComponent)")
        }
        return kept
    }

    /// 一次同步的进度快照。UI 用它画进度条和「还剩几张」。
    struct Progress {
        var text: String = ""
        /// 0…1，按字节算；总字节未知时退回按动作数
        var fraction: Double = 0
        var done: Int = 0
        var total: Int = 0
        var bytesDone: Int64 = 0
        var bytesTotal: Int64 = 0
    }

    /// 单文件上限：跟服务端 `MAX_ASSET` 对齐（512MB）。
    ///
    /// 这里**不再是「网关能收多大」**。以前卡 20MB 是因为平台公网入口对单个请求体有
    /// ~16MB 硬限，整份 PUT 必撞 413；现在 `AccountAPI.upload` 超过 8MB 就自动切片，
    /// 单片远低于那个限，所以 60MB 的壁纸也能正常同步了。
    /// 留这个数只是为了拦住「明显不该传」的东西，别把配额当硬盘用。
    static let maxSingleUpload: Int64 = 512 * 1024 * 1024

    /// 服务端不支持分片时的老口径：整份 PUT 必然撞平台网关的 ~16MB 硬限，
    /// 超过这个尺寸干脆别送（否则每轮都 413 + 超时重试，把整轮同步拖死）。
    static let legacySingleUpload: Int64 = 16 * 1024 * 1024

    struct Report {
        var uploaded = 0
        var downloaded = 0
        var removed = 0
        var skipped = 0
        var renamed = 0
        var quarantined = 0
        var errors: [String] = []
        /// 合并后的顺序（稳定 asset id / w-xxx）
        var order: [String] = []
        /// 文件名顺序，给本地偏好用；稳定 id 不再等于文件名
        var orderNames: [String] = []
        var summary: String {
            if errors.isEmpty {
                var extra = ""
                if renamed > 0 { extra += " · 改名 \(renamed)" }
                if quarantined > 0 { extra += " · 隔离本地残留 \(quarantined)" }
                return "同步完成：上传 \(uploaded) · 下载 \(downloaded) · 删除 \(removed)\(extra)"
            }
            return "同步有 \(errors.count) 处没成：\(errors[0])"
        }
    }

    // MARK: 工具

    static func sha256(of url: URL) -> String? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        var hasher = SHA256()
        while true {
            let chunk = (try? fh.read(upToCount: 4 * 1024 * 1024)) ?? nil
            guard let c = chunk, !c.isEmpty else { break }
            hasher.update(data: c)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// 往 support/sync.log 追加一行。出问题时可以直接把这个文件发出去，
    /// 不用只靠 UI 上那一句话猜。
    static func log(_ support: URL, _ msg: String) {
        let f = support.appendingPathComponent("sync.log")
        // 超过 256KB 只留最后 200 行：日志是给排障用的，不该无限长大
        if let size = (try? FileManager.default.attributesOfItem(atPath: f.path))?[.size] as? Int64,
           size > 256 * 1024,
           let text = try? String(contentsOf: f, encoding: .utf8) {
            let tail = text.split(separator: "\n").suffix(200).joined(separator: "\n")
            try? tail.write(to: f, atomically: true, encoding: .utf8)
        }
        let ts = ISO8601DateFormatter().string(from: Date())
        guard let data = "\(ts) \(msg)\n".data(using: .utf8) else { return }
        if let fh = try? FileHandle(forWritingTo: f) {
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: data)
            try? fh.close()
        } else {
            try? data.write(to: f)
        }
    }

    /// 同步状态按账号分开存：切账号时不能沿用上一个账号的 rev / 条目，
    /// 否则会把别人的壁纸当成「本地已删除」写成墓碑。
    static func stateFile(_ support: URL, key: String = "anonymous") -> URL {
        support.appendingPathComponent("sync-state-\(key).json")
    }

    static func loadState(_ support: URL, key: String = "anonymous") -> SyncState {
        guard let d = try? Data(contentsOf: stateFile(support, key: key)),
              let s = try? JSONDecoder().decode(SyncState.self, from: d) else { return SyncState() }
        return s
    }

    static func saveState(_ support: URL, _ s: SyncState, key: String = "anonymous") {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? enc.encode(s) {
            try? d.write(to: stateFile(support, key: key), options: .atomic)
        }
    }

    // MARK: 稳定 asset id

    private static let assetIDXattr = "com.zhanghangshuo.dong.assetId"

    static func readAssetID(_ url: URL) -> String? {
        let n = assetIDXattr.withCString { name in
            url.path.withCString { path in getxattr(path, name, nil, 0, 0, 0) }
        }
        guard n > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: Int(n) + 1)
        let got = assetIDXattr.withCString { name in
            url.path.withCString { path in getxattr(path, name, &buf, n, 0, 0) }
        }
        guard got > 0 else { return nil }
        buf[Int(got)] = 0
        return String(cString: buf)
    }

    @discardableResult
    static func writeAssetID(_ id: String, to url: URL) -> Bool {
        let bytes = Array(id.utf8)
        let rc = assetIDXattr.withCString { name in
            url.path.withCString { path in
                bytes.withUnsafeBytes { raw in
                    setxattr(path, name, raw.baseAddress, bytes.count, 0, 0)
                }
            }
        }
        return rc == 0
    }

    static func clearAssetID(_ url: URL) {
        _ = assetIDXattr.withCString { name in
            url.path.withCString { path in removexattr(path, name, 0) }
        }
    }

    private static func freshAssetID() -> String {
        "v-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() + ".mp4"
    }

    /// 给一个本地文件认领稳定 id。优先顺序：
    /// 1) 文件 xattr；2) state 里的 path→id；3) 老版本的 `v-文件名`；
    /// 4) state 里同 sha 的唯一旧条目（处理 v1 时代的改名）；
    /// 5) 云端同名同内容条目；6) 新 UUID。
    private static func claimAssetID(for file: URL,
                                     sha: String,
                                     state: inout SyncState,
                                     remote: RemoteManifest?,
                                     used: inout Set<String>) -> String {
        var candidates: [String] = []
        if let x = readAssetID(file), !x.isEmpty { candidates.append(x) }
        if let p = state.assetIDs?[file.path], !p.isEmpty { candidates.append(p) }
        // 老 id 只有在「状态/云端都证明这份文件确实就是它」时才认领，
        // 否则同名不同内容的文件会被错误挂到云端那条记录上。
        let legacy = "v-" + file.lastPathComponent
        if state.items[legacy] == sha ||
            remote?.items.contains(where: { $0.id == legacy && $0.sha256 == sha }) == true {
            candidates.append(legacy)
        }
        let baseName = file.deletingPathExtension().lastPathComponent
        // 同名同内容优先；墓碑也认领，这样从旧机器拷回原文件是「复活」而不是「新增」。
        if let r = remote?.items.first(where: { $0.sha256 == sha && $0.name == baseName }) {
            candidates.append(r.id)
        }
        // v1 时代改过名但还没同步：state / 云端里同 sha 的条目按顺序认领。
        // 多个文件内容完全一样时，这里保证它们拿到不同 id，不会互相顶掉。
        let stateMatches = state.items
            .filter { $0.value == sha && !$0.key.hasPrefix("w-") }
            .map { $0.key }.sorted()
        candidates.append(contentsOf: stateMatches)
        // 完全没有本地记录时，云端只有一条同内容条目，也可以认作同一张（跨设备改名后的首次同步）。
        // 多条同 sha 时绝不猜，避免把 11 张内容相同的预置壁纸互相顶掉。
        if stateMatches.isEmpty, let remote {
            let live = remote.items.filter { !$0.isDeleted && $0.sha256 == sha }
            if live.count == 1 { candidates.append(live[0].id) }
        }

        var chosen: String?
        for c in candidates where !used.contains(c) {
            chosen = c
            break
        }
        if chosen == nil {
            var fresh = freshAssetID()
            while used.contains(fresh) { fresh = freshAssetID() }
            chosen = fresh
        }
        guard let id = chosen else { return freshAssetID() } // 理论到不了
        used.insert(id)
        if state.assetIDs == nil { state.assetIDs = [:] }
        state.assetIDs?[file.path] = id
        writeAssetID(id, to: file)
        return id
    }

    /// 改名前先抓住 id：moveItem 会保留 xattr，但路径已经变了，事后读不到旧路径。
    @discardableResult
    static func captureAssetID(for file: URL, support: URL, stateKey: String) -> String {
        var state = loadState(support, key: stateKey)
        let id = readAssetID(file)
            ?? state.assetIDs?[file.path]
            ?? "v-" + file.lastPathComponent
        if state.assetIDs == nil { state.assetIDs = [:] }
        state.assetIDs?[file.path] = id
        writeAssetID(id, to: file)
        saveState(support, state, key: stateKey)
        return id
    }

    /// 改名后把 id 和 hash 缓存从旧路径挪到新路径，保证下一次同步不会把它当新文件。
    static func noteLocalRename(from old: URL, to new: URL, support: URL,
                                stateKey: String, capturedID: String? = nil) {
        var state = loadState(support, key: stateKey)
        let id = capturedID
            ?? readAssetID(old)
            ?? state.assetIDs?[old.path]
            ?? "v-" + old.lastPathComponent
        if state.assetIDs == nil { state.assetIDs = [:] }
        state.assetIDs?[old.path] = nil
        state.assetIDs?[new.path] = id
        var cached = state.hashes.removeValue(forKey: old.path)
        // 改名也算一次更新：mtime 不动的话，别的设备会分不清谁的名字更新
        let now = Date()
        try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: new.path)
        cached?.mtime = Int64(now.timeIntervalSince1970 * 1000)
        if let cached { state.hashes[new.path] = cached }
        writeAssetID(id, to: new)
        saveState(support, state, key: stateKey)
        log(support, "本地改名：\(old.lastPathComponent) → \(new.lastPathComponent)，id=\(id)")
    }

    // MARK: 快照

    /// 扫描本地库。webStreams 传 [(id, name, url, addedAt)]，由调用方从 streams.json 读好。
    static func snapshot(libraryDir: URL,
                         webStreams: [(id: String, name: String, url: String, addedAt: Date)],
                         support: URL,
                         state: inout SyncState,
                         remote: RemoteManifest? = nil) -> [LocalItem] {
        var out: [LocalItem] = []
        var used: Set<String> = []
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: libraryDir, includingPropertiesForKeys: nil)) ?? []
        // 先按路径排，保证同一批重复文件每次认领到的 id 顺序稳定
        for f in files.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending })
            where ["mp4", "mov", "m4v"].contains(f.pathExtension.lowercased()) {
            guard let attr = try? fm.attributesOfItem(atPath: f.path) else { continue }
            let size = (attr[.size] as? NSNumber)?.int64Value ?? 0
            let mtime = Int64((attr[.modificationDate] as? Date ?? Date()).timeIntervalSince1970 * 1000)
            let sha: String
            if let cached = state.hashes[f.path], cached.size == size, cached.mtime == mtime {
                sha = cached.sha
            } else if let h = sha256(of: f) {
                sha = h
                state.hashes[f.path] = .init(size: size, mtime: mtime, sha: h)
            } else {
                continue
            }
            let id = claimAssetID(for: f, sha: sha, state: &state, remote: remote, used: &used)
            out.append(LocalItem(id: id,
                                 name: f.deletingPathExtension().lastPathComponent,
                                 kind: "video",
                                 bytes: size,
                                 sha256: sha,
                                 updatedAt: mtime,
                                 file: f,
                                 webURL: nil))
        }
        for w in webStreams {
            let id = "w-" + w.id
            used.insert(id)
            out.append(LocalItem(id: id,
                                 name: w.name,
                                 kind: "web",
                                 bytes: 0,
                                 sha256: w.url,          // 网页壁纸用地址当「内容指纹」
                                 updatedAt: Int64(w.addedAt.timeIntervalSince1970 * 1000),
                                 file: nil,
                                 webURL: w.url))
        }
        return out
    }

    // MARK: 合并

    /// 纯函数：只决定该做什么，不动磁盘、不发网络。方便单独测。
    static func plan(local: [LocalItem], remote: RemoteManifest, state: SyncState,
                     maxBytes: Int64 = maxSingleUpload)
        -> (actions: [Action], merged: [RemoteItem], order: [String], skipped: [LocalItem]) {
        let byId = Dictionary(uniqueKeysWithValues: local.map { ($0.id, $0) })
        var merged: [RemoteItem] = []
        var actions: [Action] = []
        var handled = Set<String>()
        var skipped: [LocalItem] = []

        // 1) 云端已有的
        for r in remote.items {
            handled.insert(r.id)
            let l = byId[r.id]
            if r.isDeleted {
                if let l {
                    // 本地比墓碑新 → 说明删完又加回来了，复活它
                    if l.updatedAt > r.updatedAt {
                        merged.append(toRemote(l))
                        actions.append(.upload(l))
                    } else {
                        actions.append(l.kind == "web" ? .removeWebStream(streamId(l.id)) : .deleteLocalFile(nameOf(l)))
                        merged.append(r)
                    }
                } else {
                    merged.append(r)   // 墓碑保留，到期由服务端/客户端清理
                }
                continue
            }
            guard let l else {
                // 云端有、本地没有：要么是新设备首次同步，要么本地刚删（由第 2 步判断）
                if state.items[r.id] != nil {
                    // 上次同步时还在 → 是本地删掉的，补一条墓碑
                    var tomb = r
                    tomb.deleted = true
                    tomb.updatedAt = Int64(Date().timeIntervalSince1970 * 1000)
                    merged.append(tomb)
                } else {
                    actions.append(r.kind == "web" ? .addWebStream(r) : .download(r, replacing: nil))
                    merged.append(r)
                }
                continue
            }
            if l.sha256 == r.sha256 {
                // 内容没变，只是名字可能变了：谁新听谁的，改名不再等于删旧加新
                if l.name == r.name || l.updatedAt >= r.updatedAt {
                    merged.append(toRemote(l))
                } else {
                    let ext = l.file?.pathExtension ?? "mp4"
                    actions.append(.renameLocalFile(id: r.id,
                                                    from: nameOf(l),
                                                    to: (r.name as NSString).appendingPathExtension(ext) ?? r.name))
                    merged.append(r)
                }
            } else if l.updatedAt >= r.updatedAt {
                if l.bytes >= maxBytes {
                    // 本地这份太大传不上去：保留云端旧版，别把清单改成本地这份
                    skipped.append(l)
                    merged.append(r)
                } else {
                    merged.append(toRemote(l))
                    actions.append(.upload(l))
                }
            } else {
                // 云端内容更新：下载成功后才清旧名，避免下载失败时本地一份也不剩
                let replaceName: String? = (l.kind != "web" && l.file != nil) ? nameOf(l) : nil
                actions.append(r.kind == "web" ? .addWebStream(r) : .download(r, replacing: replaceName))
                merged.append(r)
            }
        }

        // 2) 本地多出来的：新加的，或者上次没同步过
        for l in local where !handled.contains(l.id) {
            // 上一轮传到一半断了：文件已经上传成功，只是清单没写上去
            if let done = state.synced?[l.id], done == l.sha256 {
                merged.append(toRemote(l))
                continue
            }
            if state.items[l.id] != nil {
                // 上次同步过、云端现在没有 → 云端被别的设备删了
                var tomb = toRemote(l)
                tomb.deleted = true
                tomb.updatedAt = Int64(Date().timeIntervalSince1970 * 1000)
                merged.append(tomb)
                actions.append(l.kind == "web" ? .removeWebStream(streamId(l.id)) : .deleteLocalFile(nameOf(l)))
            } else if l.bytes >= maxBytes {
                // 超大文件：不写进清单（否则别的设备会来下载一个不存在的资产），
                // 也不发请求，直接记一笔跳过
                skipped.append(l)
            } else {
                merged.append(toRemote(l))
                actions.append(.upload(l))
            }
        }

        // 3) 顺序：云端改过就用云端的，否则把本地顺序推上去
        let localOrder = local.map { $0.id }
        let order = remote.rev > state.rev && !remote.order.isEmpty ? remote.order : localOrder
        let skippedIds = Set(skipped.map { $0.id })
        return (actions, merged, order.filter { !skippedIds.contains($0) }, skipped)
    }

    private static func nameOf(_ l: LocalItem) -> String {
        l.file?.lastPathComponent ?? l.name
    }

    private static func streamId(_ id: String) -> String {
        id.hasPrefix("w-") ? String(id.dropFirst(2)) : id
    }

    private static func toRemote(_ l: LocalItem) -> RemoteItem {
        RemoteItem(id: l.id, name: l.name, kind: l.kind, bytes: l.bytes,
                   sha256: l.sha256, updatedAt: l.updatedAt,
                   webURL: l.webURL, deleted: false)
    }

    // MARK: 执行

    /// 跑一次完整同步。lib 的回调都在调用方线程（内部用串行队列，外面自己切主线程）。
    static func run(session: AccountSession,
                    libraryDir: URL,
                    support: URL,
                    stateKey: String = "anonymous",
                    webStreams: [(id: String, name: String, url: String, addedAt: Date)],
                    cancel: CancelToken? = nil,
                    addWebStream: (String, String, String) -> Void,
                    removeWebStream: (String) -> Void,
                    progress: ((Progress) -> Void)? = nil) -> Result<Report, AccountError> {
        /// 退出登录 / 换账号了：立刻收手，清单也不写了（写了会把旧账号的结论落到新状态里）
        func aborted() -> Bool { cancel?.isCancelled ?? false }

        if aborted() { return .failure(.cancelled) }
        var state = loadState(support, key: stateKey)
        var report = Report()

        let knownBefore = Set(state.items.keys)
        let remoteResult = AccountAPI.manifest(token: session.token, cancel: cancel)
        guard case let .success(remote) = remoteResult else {
            if case let .failure(e) = remoteResult { return .failure(e) }
            return .failure(.decoding)
        }
        if aborted() { return .failure(.cancelled) }

        var local = snapshot(libraryDir: libraryDir, webStreams: webStreams,
                             support: support, state: &state, remote: remote)

        // 新设备第一次登录一个「云端已有内容」的账号：state 还是空的，
        // 本地残留（预置壁纸 / 上一个用户的文件）绝不能当新增上传，否则会重演覆盖事故。
        let firstLogin = state.rev < 0 && state.items.isEmpty && !remote.items.isEmpty
        if firstLogin {
            // 只认活着的条目；墓碑里的旧 id 不代表这台机器上的同名文件属于这个账号。
            let remoteIDs = Set(remote.items.filter { !$0.isDeleted }.map { $0.id })
            let before = local.count
            local = quarantineForeignFiles(local, remoteIDs: remoteIDs,
                                           support: support, state: &state, stateKey: stateKey,
                                           removeWebStream: removeWebStream)
            report.quarantined = max(0, before - local.count)
            if report.quarantined > 0 {
                log(support, "首次登录保护：隔离 \(report.quarantined) 个本地文件，云端为准")
            }
        }

        // 分片能力要先探：探到才敢切，探不到就得退回「整份上传」的老尺寸限制
        let chunkOK = AccountAPI.supportsChunkedUpload()
        let cap = chunkOK ? maxSingleUpload : legacySingleUpload
        if !chunkOK {
            log(support, "服务端没报分片能力，按整份上传处理（单张上限 \(cap / (1024 * 1024))MB）")
        }

        let (actions, merged, order, oversized) = plan(local: local, remote: remote, state: state,
                                                      maxBytes: cap)
        if !oversized.isEmpty {
            let limitMB = cap / (1024 * 1024)
            log(support, "跳过 \(oversized.count) 张超大文件（≥\(limitMB)MB，暂不上传）")
            report.skipped = oversized.count
        }

        // 上传失败要重试一次：清单里先不写它，免得下次以为已同步
        var failedIds = Set<String>()
        // 边传边写清单：不然中途退出登录，账号里就是空的（用户遇到的就是这个）
        var liveRev = remote.rev
        var uploadedItems: [RemoteItem] = []

        func pushPartial() {
            if aborted() { return }
            var items = remote.items
            let known = Set(items.map { $0.id })
            for it in uploadedItems where !known.contains(it.id) { items.append(it) }
            guard !items.isEmpty else { return }
            let order = local.map { $0.id }.filter { id in items.contains { $0.id == id && !$0.isDeleted } }
            if case let .success((rev, _)) = AccountAPI.putManifest(token: session.token,
                                                                    ifMatch: liveRev,
                                                                    items: items, order: order,
                                                                    cancel: cancel) {
                liveRev = rev
            }
        }

        // 进度要按「整个库」显示：已经同步过的也算进去，
        // 否则用户看到「第 3/8 张」会以为库里只有 8 张（其实 21 张，13 张早传完了）。
        let pendingCount = actions.count
        let total = local.count
        let alreadyDone = max(0, total - pendingCount)
        var step = 0
        // 总字节：上传按文件大小，下载按清单里记的大小
        func sizeOf(_ a: Action) -> Int64 {
            switch a {
            case let .upload(i): return i.bytes
            case let .download(r, _): return r.bytes
            default: return 0
            }
        }
        let pendingBytes = actions.reduce(Int64(0)) { $0 + sizeOf($1) }
        let libraryBytes = local.reduce(Int64(0)) { $0 + $1.bytes }
        // 总数取「整库字节」，已传的部分算进进度；下载类动作不占库字节，退回待处理字节
        let bytesTotal = max(pendingBytes, libraryBytes)
        var bytesDone: Int64 = max(0, bytesTotal - pendingBytes)

        func emit(_ text: String, extra: Int64 = 0) {
            var p = Progress()
            p.text = text
            p.done = alreadyDone + step
            p.total = total
            p.bytesDone = bytesDone + extra
            p.bytesTotal = bytesTotal
            p.fraction = bytesTotal > 0
                ? min(1, Double(bytesDone + extra) / Double(bytesTotal))
                : (total > 0 ? Double(step) / Double(total) : 0)
            progress?(p)
        }

        log(support, "开始同步：本地 \(local.count) 张，已同步 \(alreadyDone) 张，待处理 \(pendingCount) 个，整库 \(bytesTotal / 1024 / 1024)MB，rev \(remote.rev)")
        emit("正在准备…")

        for a in actions {
            if aborted() {
                log(support, "同步已取消（退出登录或换账号），本轮只完成 \(report.uploaded) 张")
                return .failure(.cancelled)
            }
            step += 1
            // 文案里不再带计数（计数在下面那行明细），避免和明细重复
            let label: String
            switch a {
            case let .upload(i): label = "正在上传 · \(i.name)"
            case let .download(r, _): label = "正在下载 · \(r.name)"
            case .deleteLocalFile: label = "正在清理本地已删除的壁纸…"
            case let .renameLocalFile(_, from, to): label = "正在改名 · \(from) → \(to)"
            case .addWebStream: label = "正在添加网页壁纸…"
            case .removeWebStream: label = "正在移除网页壁纸…"
            }
            emit(label)
            switch a {
            case let .upload(item):
                guard let file = item.file else { break }
                let emitLock = NSLock()
                var lastPercent = -1
                var uploadResult: Result<String, AccountError> = .failure(.network("未开始"))
                for attempt in 1...2 {
                if aborted() { uploadResult = .failure(.cancelled); break }
                uploadResult = AccountAPI.upload(token: session.token, id: item.id, file: file,
                                         cancel: cancel,
                                         onProgress: { sent, _ in
                    // 每涨 1% 才刷一次界面
                    emitLock.lock()
                    let pct = Int(Double(sent) / Double(max(item.bytes, 1)) * 100)
                    let should = pct > lastPercent
                    if should { lastPercent = pct }
                    emitLock.unlock()
                    if should { emit(label, extra: sent) }
                })
                if case .success = uploadResult { break }
                if case .failure(.cancelled) = uploadResult { break }
                if attempt == 1 {
                    if case let .failure(e) = uploadResult {
                        log(support, "上传重试 \(item.id)：\(e.localizedDescription)")
                    }
                    emit(label + "（重试中）", extra: 0)
                }
                }
                switch uploadResult {
                case .success:
                    report.uploaded += 1
                    // 立刻记账：下一步如果断电/被杀，这张不用重传
                    if state.synced == nil { state.synced = [:] }
                    state.synced?[item.id] = item.sha256
                    saveState(support, state, key: stateKey)
                    uploadedItems.append(RemoteItem(id: item.id, name: item.name, kind: item.kind,
                                                    bytes: item.bytes, sha256: item.sha256,
                                                    updatedAt: item.updatedAt, webURL: item.webURL,
                                                    deleted: false))
                    pushPartial()     // 传一张就登记一张，断了也不至于全丢
                case let .failure(e):
                    if case .cancelled = e {
                        log(support, "同步已取消（上传途中），下一轮再续")
                        return .failure(.cancelled)
                    }
                    failedIds.insert(item.id)
                    report.errors.append("\(item.name)：\(e.localizedDescription)")
                    log(support, "上传失败 \(item.id)：\(e.localizedDescription)")
                }
            case let .download(item, replacing):
                let name = item.name.isEmpty ? item.id : item.name
                let ext = item.kind == "web" ? "" : ".mp4"
                let dest = libraryDir.appendingPathComponent(sanitize(name) + ext)
                switch AccountAPI.download(token: session.token, id: item.id, to: dest, cancel: cancel) {
                case .success:
                    report.downloaded += 1
                    // 下载后校正 mtime，否则下次比较会以为是本地新改的
                    try? FileManager.default.setAttributes(
                        [.modificationDate: Date(timeIntervalSince1970: Double(item.updatedAt) / 1000)],
                        ofItemAtPath: dest.path)
                    if item.kind != "web" {
                        if state.assetIDs == nil { state.assetIDs = [:] }
                        writeAssetID(item.id, to: dest)
                        state.assetIDs?[dest.path] = item.id
                        // 下载成功后才清掉旧名字，失败时本地原文件仍在
                        if let replacing, replacing != dest.lastPathComponent {
                            let old = libraryDir.appendingPathComponent(replacing)
                            clearAssetID(old)
                            state.assetIDs?[old.path] = nil
                            state.hashes[old.path] = nil
                            try? FileManager.default.trashItem(at: old, resultingItemURL: nil)
                        }
                    }
                case let .failure(e):
                    if case .cancelled = e {
                        log(support, "同步已取消（下载途中），下一轮再续")
                        return .failure(.cancelled)
                    }
                    failedIds.insert(item.id)
                    report.errors.append("\(item.name)：\(e.localizedDescription)")
                    log(support, "下载失败 \(item.id)：\(e.localizedDescription)")
                }
            case let .deleteLocalFile(name):
                let url = libraryDir.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: url.path) {
                    clearAssetID(url)
                    state.assetIDs?[url.path] = nil
                    state.hashes[url.path] = nil
                    try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
                    report.removed += 1
                }
            case let .renameLocalFile(id, from, to):
                let src = libraryDir.appendingPathComponent(from)
                let dst = libraryDir.appendingPathComponent(sanitize(to))
                guard FileManager.default.fileExists(atPath: src.path) else { break }
                if dst.path != src.path, FileManager.default.fileExists(atPath: dst.path) {
                    try? FileManager.default.trashItem(at: dst, resultingItemURL: nil)
                }
                if (try? FileManager.default.moveItem(at: src, to: dst)) != nil {
                    report.renamed += 1
                    state.assetIDs?[src.path] = nil
                    state.assetIDs?[dst.path] = id
                    state.hashes[dst.path] = state.hashes.removeValue(forKey: src.path)
                    writeAssetID(id, to: dst)
                    if let updated = remote.items.first(where: { $0.id == id })?.updatedAt {
                        try? FileManager.default.setAttributes(
                            [.modificationDate: Date(timeIntervalSince1970: Double(updated) / 1000)],
                            ofItemAtPath: dst.path)
                        if var cached = state.hashes[dst.path] { cached.mtime = updated; state.hashes[dst.path] = cached }
                    }
                    log(support, "云端改名落地：\(from) → \(to)")
                }
            case let .addWebStream(item):
                if let u = item.webURL { addWebStream(String(item.id.dropFirst(2)), item.name, u) }
                report.downloaded += 1
            case let .removeWebStream(id):
                removeWebStream(id)
                report.removed += 1
            }
            bytesDone += sizeOf(a)
            emit(label)
        }

        // 失败的条目从清单里摘掉，下轮还会再试
        let finalItems = merged.filter { !failedIds.contains($0.id) }
        let finalOrder = order.filter { !failedIds.contains($0) }

        // 取消发生在收尾之前：清单不能写，写了等于替新账号/未登录状态做了决定
        if aborted() {
            log(support, "同步已取消，清单未写入")
            return .failure(.cancelled)
        }
        emit("正在更新云端清单…")
        switch AccountAPI.putManifest(token: session.token, ifMatch: liveRev,
                                      items: finalItems, order: finalOrder, cancel: cancel) {
        case let .success((rev, _)):
            state.rev = rev
            state.items = Dictionary(uniqueKeysWithValues: finalItems.filter { !$0.isDeleted }.map { ($0.id, $0.sha256) })
            state.synced = [:]      // 清单已落地，待传记录作废
            saveState(support, state, key: stateKey)
        case let .failure(e):
            report.errors.append("清单没写上去：\(e.localizedDescription)")
        }

        // 这一轮新产生的墓碑，云端文件直接回收（否则单设备删除会一直占配额）
        for item in finalItems where item.isDeleted && knownBefore.contains(item.id) {
            if item.kind != "web" { AccountAPI.deleteAsset(token: session.token, id: item.id, cancel: cancel) }
        }
        log(support, "同步结束：上传 \(report.uploaded) 下载 \(report.downloaded) 删除 \(report.removed) 改名 \(report.renamed) 隔离 \(report.quarantined) 失败 \(report.errors.count)")
        report.order = finalOrder
        // id 已经是稳定值，不再是文件名；把清单里的 name 还原成本地文件名给偏好用。
        let diskNames = Dictionary(uniqueKeysWithValues: local.compactMap { item -> (String, String)? in
            guard item.kind == "video", let file = item.file else { return nil }
            return (item.id, file.lastPathComponent)
        })
        let namesByID = Dictionary(uniqueKeysWithValues: finalItems.compactMap { item -> (String, String)? in
            guard item.kind == "video", !item.isDeleted else { return nil }
            if let disk = diskNames[item.id] { return (item.id, disk) }
            guard !item.name.isEmpty else { return nil }
            return (item.id, sanitize(item.name) + ".mp4")
        })
        report.orderNames = finalOrder.compactMap { namesByID[$0] }
        report.skipped = max(0, local.count - report.uploaded)
        return .success(report)
    }

    private static func sanitize(_ s: String) -> String {
        s.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
    }
}
