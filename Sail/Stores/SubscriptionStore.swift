import Foundation
import Observation

/// 一条订阅：名称 + 链接 + 解析出的节点 + 机场返回的流量/到期信息。
struct Subscription: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var url: String
    var nodes: [ProxyNode] = []
    var updatedAt: Date?
    var lastError: String?

    // 抓取参数（对齐 Clash Verge）
    var userAgent: String = "clash-verge/v2.5.0"  // 空 = 用默认 UA 链
    var timeoutSec: Int = 60                       // HTTP 请求超时
    var autoUpdate: Bool = true                    // 允许自动更新
    var updateIntervalMin: Int = 1440              // 更新间隔（分钟）
    var updateViaProxy: Bool = false               // 更新时经内核混合端口拉取（默认直连；内核未运行时自动回退直连）
    var localFilePath: String?                     // 本地订阅文件路径；nil = 远程 URL 订阅
    var localFileBookmark: Data?                   // 本地订阅 security-scoped bookmark；非沙盒下可为空
    /// 前置代理（链式）：本订阅所有节点先经这个节点再连出（节点自带 dialer-proxy/detour 的保持原链，
    /// 前置挂在链头）。可选自任意订阅；按「订阅 ID + 节点名」引用，订阅刷新后仍能对上。Optional → 旧数据可解码。
    var dialer: DialerRef?

    // 来自 subscription-userinfo 头（字节）
    var upload: Int64 = 0
    var download: Int64 = 0
    var total: Int64 = 0
    var expire: Date?

    var used: Int64 { upload + download }
    var hasTraffic: Bool { total > 0 }
    var usedFraction: Double { total > 0 ? min(1, Double(used) / Double(total)) : 0 }
    var isLocalFile: Bool { localFilePath != nil }
}

/// 前置代理引用：某订阅里的某个节点（按名称，刷新后 outboundJSON 会变、名称稳定）。
struct DialerRef: Codable, Equatable, Hashable {
    var subscriptionID: UUID
    var nodeName: String
}

/// 抓取结果：节点 + 机场用量信息 + 远端名称（Content-Disposition 文件名）。
struct SubFetchResult {
    var nodes: [ProxyNode]
    var upload: Int64 = 0
    var download: Int64 = 0
    var total: Int64 = 0
    var expire: TimeInterval = 0
    var remoteName: String?
    var clashText: String?   // 原始 Clash YAML（用于导入订阅自带 rules/rule-providers）
    var earlierUAFailed = false   // 首选 UA 请求失败、换 UA 才拿到：内容格式不代表这个订阅本来的样子
}

/// 订阅存储：增删改查 + 抓取解析 + 持久化到 <应用支持目录>/Sail/subscriptions.json。
@MainActor
@Observable
final class SubscriptionStore {
    static let shared = SubscriptionStore()

    private(set) var subscriptions: [Subscription] = []
    private(set) var busyIDs: Set<UUID> = []
    /// 当前选中的订阅 ID（决定节点 / 分组范围）。未显式选择时回退到第一个订阅。
    /// 节点选择不再存在这里——统一收敛到 ProxyGroupStore 的每订阅每组 override（见 ProxyTopology / ProxyGroupStore）。
    private(set) var selectedSubscriptionID: UUID?

    private var fileURL: URL { KernelPaths.supportDir.appendingPathComponent("subscriptions.json") }
    private var subSelectionURL: URL { KernelPaths.supportDir.appendingPathComponent("selected-subscription.json") }

    private init() { load(); loadSubSelection() }

    var allNodes: [ProxyNode] { subscriptions.flatMap(\.nodes) }

    /// 当前订阅：优先显式选中的；否则回退到第一个订阅（永远有一个活跃订阅，只要有订阅存在）。
    var selectedSubscription: Subscription? {
        if let id = selectedSubscriptionID, let s = subscriptions.first(where: { $0.id == id }) { return s }
        return subscriptions.first
    }

    func isBusy(_ id: UUID) -> Bool { busyIDs.contains(id) }

    // MARK: 前置代理

    /// 解析订阅的前置节点；未设置、或引用的订阅/节点已不存在 → nil（此时不加前置，直接拨号）。
    func dialerNode(for sub: Subscription?) -> ProxyNode? {
        guard let ref = sub?.dialer,
              let src = subscriptions.first(where: { $0.id == ref.subscriptionID }) else { return nil }
        return src.nodes.first { $0.label == ref.nodeName }
    }

    /// 「走订阅」规则引用的其它订阅（不含当前订阅），供组装配置时一并加载。
    func ruleTargetSubscriptions(excluding current: UUID?) -> [ProxyTopology.ExtraSubscription] {
        let ids = RuleStore.shared.referencedSubscriptionIDs
        return subscriptions
            .filter { ids.contains($0.id) && $0.id != current && !$0.nodes.isEmpty }
            .map { ProxyTopology.ExtraSubscription(id: $0.id, name: $0.name, nodes: $0.nodes, dialer: dialerNode(for: $0)) }
    }

    /// 参与当前运行配置的订阅：当前订阅 + 被「走订阅」规则引用的。
    private var activeSubscriptions: [Subscription] {
        let ids = RuleStore.shared.referencedSubscriptionIDs.union([selectedSubscription?.id].compactMap { $0 })
        return subscriptions.filter { ids.contains($0.id) }
    }

    /// 该订阅是否影响当前运行配置：自己参与其中，或提供了其中某个订阅的前置节点。
    private func affectsRunningConfig(_ id: UUID) -> Bool {
        activeSubscriptions.contains { $0.id == id || $0.dialer?.subscriptionID == id }
    }

    /// 设置 / 清除订阅的前置代理；改的是正在使用的订阅则重建运行配置。
    func setDialer(_ id: UUID, _ ref: DialerRef?) async {
        guard let i = subscriptions.firstIndex(where: { $0.id == id }), subscriptions[i].dialer != ref else { return }
        subscriptions[i].dialer = ref
        save()
        if activeSubscriptions.contains(where: { $0.id == id }) {
            await KernelRunner.shared.restartIfConfigChanged()
        }
    }

    /// 切换当前订阅：整套出站（节点 + 分组 + 选择 override，均按订阅）随之变化，运行中重建配置生效。
    func selectSubscription(_ id: UUID) async {
        guard subscriptions.contains(where: { $0.id == id }) else { return }
        selectedSubscriptionID = id
        saveSubSelection()
        await KernelRunner.shared.restartIfConfigChanged()
    }

    // MARK: 动作

    func add(name: String, url: String,
             userAgent: String = "clash-verge/v2.5.0", timeoutSec: Int = 60,
             autoUpdate: Bool = true, updateIntervalMin: Int = 1440, updateViaProxy: Bool = false) async {
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        // 名称留空 → 抓取后用机场返回的名字，再不行才用「订阅 N」
        var sub = Subscription(name: name.trimmingCharacters(in: .whitespaces), url: trimmedURL)
        sub.userAgent = userAgent.trimmingCharacters(in: .whitespaces)
        sub.timeoutSec = max(5, timeoutSec)
        sub.autoUpdate = autoUpdate
        sub.updateIntervalMin = max(1, updateIntervalMin)
        sub.updateViaProxy = updateViaProxy
        let index = subscriptions.count
        subscriptions.append(sub)
        save()
        await refresh(sub.id, autoNameIndex: index)
    }

    func addLocalFile(_ fileURL: URL) async {
        let path = fileURL.path
        let displayName = fileURL.deletingPathExtension().lastPathComponent
        var sub = Subscription(name: displayName, url: path)
        sub.autoUpdate = false
        sub.updateViaProxy = false
        sub.localFilePath = path
        sub.localFileBookmark = try? fileURL.bookmarkData(options: [.withSecurityScope],
                                                          includingResourceValuesForKeys: nil,
                                                          relativeTo: nil)
        subscriptions.append(sub)
        save()
        await refresh(sub.id)
    }

    /// 每个订阅最近一次刷新的序号：换链接时旧链接的请求可能还在路上，晚到的结果不能覆盖新的。
    @ObservationIgnored private var refreshGen: [UUID: Int] = [:]
    /// 上次尝试刷新的时间（无论成败，只在内存里）：失败的订阅据此降低自动重试频率。
    @ObservationIgnored private var lastAttempt: [UUID: Date] = [:]

    private func beginRefresh(_ id: UUID) -> Int {
        let gen = (refreshGen[id] ?? 0) + 1
        refreshGen[id] = gen
        lastAttempt[id] = Date()
        busyIDs.insert(id)
        return gen
    }

    private func endRefresh(_ id: UUID, _ gen: Int) {
        if refreshGen[id] == gen { busyIDs.remove(id) }
    }

    private func isCurrent(_ id: UUID, _ gen: Int) -> Bool {
        refreshGen[id] == gen && subscriptions.contains { $0.id == id }
    }

    func refresh(_ id: UUID, autoNameIndex: Int? = nil, viaProxy: Bool = false) async {
        guard let idx = subscriptions.firstIndex(where: { $0.id == id }) else { return }
        if let path = subscriptions[idx].localFilePath {
            await refreshLocal(id, path: path, viaProxy: viaProxy)
            return
        }
        let url = subscriptions[idx].url
        let ua = subscriptions[idx].userAgent
        let timeout = subscriptions[idx].timeoutSec
        // 「更新(代理)」：经本地混合端口拉取（直连被墙时可用，需内核在运行）
        let proxyPort = (viaProxy && KernelRunner.shared.isRunning) ? SettingsStore.shared.mixedPort : nil
        let gen = beginRefresh(id)
        defer { endRefresh(id, gen) }
        do {
            let result = try await Self.fetchNodes(from: url, userAgent: ua, timeoutSec: timeout, proxyPort: proxyPort)
            await applyRefreshResult(id, gen: gen,
                                     nodes: result.nodes,
                                     autoName: result.remoteName ?? String(localized: "订阅 \(autoNameIndex ?? idx)"),
                                     traffic: (result.upload, result.download, result.total, result.expire),
                                     clashText: result.clashText,
                                     keepRules: result.earlierUAFailed,
                                     proxyPort: proxyPort)
            return
        } catch {
            guard isCurrent(id, gen), let i = subscriptions.firstIndex(where: { $0.id == id }) else { return }
            subscriptions[i].lastError = (error as? KernelError)?.description ?? error.localizedDescription
            if subscriptions[i].name.isEmpty {
                subscriptions[i].name = String(localized: "订阅 \(autoNameIndex ?? i)")
            }
        }
        save()
    }

    private func refreshLocal(_ id: UUID, path: String, viaProxy: Bool) async {
        let gen = beginRefresh(id)
        defer { endRefresh(id, gen) }
        do {
            guard let idx = subscriptions.firstIndex(where: { $0.id == id }) else { return }
            let url = try localFileURL(for: id, fallbackPath: path)
            let didAccess = url.startAccessingSecurityScopedResource()
            defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
            let text = try String(contentsOf: url, encoding: .utf8)
            let sub = subscriptions[idx]
            let proxyPort = (viaProxy && KernelRunner.shared.isRunning) ? SettingsStore.shared.mixedPort : nil
            guard let nodes = await Self.parse(text, userAgent: sub.userAgent, timeoutSec: sub.timeoutSec, proxyPort: proxyPort),
                  !nodes.isEmpty else {
                throw KernelError.message(String(localized: "未解析到节点（暂不支持该本地订阅格式？）"))
            }
            await applyRefreshResult(id, gen: gen,
                                     nodes: nodes,
                                     autoName: url.deletingPathExtension().lastPathComponent,
                                     traffic: nil,
                                     clashText: ClashYAMLParser.looksLikeClash(text) ? text : nil,
                                     proxyPort: proxyPort)
        } catch {
            guard isCurrent(id, gen), let i = subscriptions.firstIndex(where: { $0.id == id }) else { return }
            subscriptions[i].lastError = (error as? KernelError)?.description ?? error.localizedDescription
            save()
        }
    }

    /// 换过链接、还没成功刷新的订阅：现有分组和规则属于旧链接，拿到新内容时要先清掉。
    @ObservationIgnored private var staleRuleIDs: Set<UUID> = []

    private func applyRefreshResult(_ id: UUID, gen: Int,
                                    nodes: [ProxyNode],
                                    autoName: String?,
                                    traffic: (upload: Int64, download: Int64, total: Int64, expire: TimeInterval)?,
                                    clashText: String?,
                                    keepRules: Bool = false,
                                    proxyPort: Int?) async {
        guard isCurrent(id, gen), let i = subscriptions.firstIndex(where: { $0.id == id }) else { return }
        subscriptions[i].nodes = nodes
        subscriptions[i].updatedAt = Date()
        subscriptions[i].lastError = nil
        if let traffic {
            subscriptions[i].upload = traffic.upload
            subscriptions[i].download = traffic.download
            subscriptions[i].total = traffic.total
            subscriptions[i].expire = traffic.expire > 0 ? Date(timeIntervalSince1970: traffic.expire) : nil
        }
        if subscriptions[i].name.isEmpty, let autoName {
            subscriptions[i].name = autoName
        }
        save()
        if staleRuleIDs.remove(id) != nil { clearSubrules(id) }
        if SettingsStore.shared.importSubscriptionRules {
            if let clashText {
                await rebuildSubrules(id, gen: gen, clashText: clashText, proxyPort: proxyPort)
            } else if !keepRules {   // 一次网络错误不该清掉仍可用的机场分组和规则
                clearSubrules(id)
            }
        }
        // 当前订阅 / 前置节点所在订阅 / 被「走订阅」规则引用的订阅刷新 → 重建运行配置。
        if affectsRunningConfig(id) {
            await KernelRunner.shared.restartIfConfigChanged()
        }
    }

    func refreshAll() async {
        // 正在刷新的跳过：重来一次会作废它的结果，万一第二次失败就两头落空
        for sub in subscriptions where !isBusy(sub.id) { await refresh(sub.id, viaProxy: sub.updateViaProxy) }
    }

    // MARK: 自动更新

    private var autoUpdateTask: Task<Void, Never>?

    /// 启动自动更新调度：每分钟检查一次，到期且开启自动更新的订阅就刷新（内核在跑则经代理）。
    func startAutoUpdate() {
        autoUpdateTask?.cancel()
        autoUpdateTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled, let self else { break }
                await self.runDueAutoUpdates()
            }
        }
    }

    private func runDueAutoUpdates() async {
        let now = Date()
        for sub in subscriptions where sub.autoUpdate && !isBusy(sub.id) {
            let interval = Double(sub.updateIntervalMin) * 60
            let due = sub.updatedAt.map { now.timeIntervalSince($0) >= interval } ?? true
            // 失败的不更新 updatedAt、会一直「到期」：隔半小时再试，别每分钟去敲机场
            let rested = lastAttempt[sub.id].map { now.timeIntervalSince($0) >= min(interval, 1800) } ?? true
            if due, rested { await refresh(sub.id, viaProxy: sub.updateViaProxy) }
        }
    }

    /// 某订阅的导入规则缓存目录（route.json + rule_set 源文件）。
    nonisolated static func subrulesDir(_ id: UUID) -> URL {
        KernelPaths.supportDir.appendingPathComponent("subrules/\(id.uuidString)", isDirectory: true)
    }

    private func clearSubrules(_ id: UUID) {
        let dir = Self.subrulesDir(id)
        if FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    private func rebuildSubrules(_ id: UUID, gen: Int, clashText: String, proxyPort: Int?) async {
        let finalDir = Self.subrulesDir(id)
        let parent = finalDir.deletingLastPathComponent()
        let tmpDir = parent.appendingPathComponent("\(id.uuidString).tmp-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.removeItem(at: tmpDir)
        let ok = await ClashRuleImport.build(yaml: clashText,
                                             into: tmpDir,
                                             hasProxy: true,
                                             proxyPort: proxyPort)
        guard isCurrent(id, gen) else {   // 下载规则集期间又刷新了一次，或订阅已删除
            try? FileManager.default.removeItem(at: tmpDir)
            return
        }
        guard ok else {
            try? FileManager.default.removeItem(at: tmpDir)
            // 节点刷新已成功；规则构建失败时保留旧 subrules，避免一次网络或规则集错误清掉仍可用的缓存。
            NSLog("%@", "[Sail] 订阅节点已刷新，但导入订阅规则失败，继续沿用旧规则缓存 id=\(id.uuidString)")
            return
        }
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: finalDir)
        do {
            try FileManager.default.moveItem(at: tmpDir, to: finalDir)
        } catch {
            try? FileManager.default.removeItem(at: tmpDir)
        }
    }

    /// 解析本地文件的 security-scoped bookmark 并返回 URL。
    /// 不缓存 URL，因为 security-scoped 访问权限需要在调用方显式管理。
    /// 调用方需要使用 startAccessingSecurityScopedResource() / stopAccessingSecurityScopedResource() 管理访问周期。
    private func localFileURL(for id: UUID, fallbackPath: String) throws -> URL {
        guard let idx = subscriptions.firstIndex(where: { $0.id == id }),
              let bookmark = subscriptions[idx].localFileBookmark else {
            // 没有 bookmark，使用 fallback path（非沙盒场景）
            return URL(fileURLWithPath: fallbackPath)
        }

        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark,
                          options: [.withSecurityScope],
                          relativeTo: nil,
                          bookmarkDataIsStale: &stale)

        // 如果 bookmark 已过期，更新它
        if stale {
            subscriptions[idx].localFileBookmark = try? url.bookmarkData(options: [.withSecurityScope],
                                                                         includingResourceValuesForKeys: nil,
                                                                         relativeTo: nil)
            subscriptions[idx].localFilePath = url.path
            subscriptions[idx].url = url.path
            save()
        }

        return url
    }

    func remove(_ id: UUID) {
        // 删的是当前订阅 / 前置节点所在订阅 / 被规则引用的订阅 → 出站变化。
        let wasActive = affectsRunningConfig(id)
        subscriptions.removeAll { $0.id == id }
        clearSubrules(id)   // 清理导入规则缓存
        if selectedSubscriptionID == id {
            selectedSubscriptionID = nil
            saveSubSelection()
        }
        save()
        // 删的是当前订阅 → 出站集合变化，重建运行配置（无订阅则回到全直连）。
        if wasActive {
            Task { await KernelRunner.shared.restartIfConfigChanged() }
        }
    }

    func rename(_ id: UUID, to name: String) {
        guard let i = subscriptions.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        subscriptions[i].name = trimmed
        save()
    }

    /// 编辑订阅信息：名称 / 链接 / 抓取参数（UA、超时、更新间隔、自动更新、是否经内核代理）。链接变更则重新抓取。
    func update(_ id: UUID, name: String, url: String,
                userAgent: String, timeoutSec: Int, autoUpdate: Bool,
                updateIntervalMin: Int, updateViaProxy: Bool) async {
        guard let i = subscriptions.firstIndex(where: { $0.id == id }) else { return }
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let urlChanged = !trimmedURL.isEmpty && trimmedURL != subscriptions[i].url
        if !trimmedName.isEmpty { subscriptions[i].name = trimmedName }
        if urlChanged { subscriptions[i].url = trimmedURL; staleRuleIDs.insert(id) }
        subscriptions[i].userAgent = userAgent.trimmingCharacters(in: .whitespaces)
        subscriptions[i].timeoutSec = max(5, timeoutSec)
        subscriptions[i].autoUpdate = autoUpdate
        subscriptions[i].updateIntervalMin = max(1, updateIntervalMin)
        subscriptions[i].updateViaProxy = updateViaProxy
        save()
        if urlChanged { await refresh(id, viaProxy: updateViaProxy) }
    }

    // MARK: 抓取

    /// 不同机场按 UA 决定格式/是否放行/版本门槛。优先用 sing-box UA 拿原生配置
    /// （零转换、节点最全），失败或解析不出再退回较新的 clash-verge UA。
    private static let userAgents = ["sing-box/1.13.0", "clash-verge/v2.5.0"]

    private static func fetchNodes(from urlString: String, userAgent: String, timeoutSec: Int, proxyPort: Int?) async throws -> SubFetchResult {
        // UA：用户指定的优先，再用默认链兜底（去重）
        var uas: [String] = []
        let custom = userAgent.trimmingCharacters(in: .whitespaces)
        if !custom.isEmpty { uas.append(custom) }
        for u in userAgents where !uas.contains(u) { uas.append(u) }
        var lastError: Error = KernelError.message(String(localized: "未解析到节点（暂不支持该订阅格式？）"))
        var failed = false
        for ua in uas {
            let text: String
            let resp: HTTPURLResponse
            do {
                (text, resp) = try await fetchText(urlString, userAgent: ua, timeoutSec: timeoutSec, proxyPort: proxyPort)
            } catch {
                lastError = error
                failed = true
                continue
            }
            if let nodes = await parse(text, userAgent: ua, timeoutSec: timeoutSec, proxyPort: proxyPort), !nodes.isEmpty {
                var result = SubFetchResult(nodes: nodes)
                result.earlierUAFailed = failed
                applyHeaders(resp, into: &result)
                if ClashYAMLParser.looksLikeClash(text) { result.clashText = text }
                return result
            }
        }
        throw lastError
    }

    /// 解析 subscription-userinfo（流量/到期）与 content-disposition（名称）。
    private static func applyHeaders(_ resp: HTTPURLResponse, into result: inout SubFetchResult) {
        if let info = resp.value(forHTTPHeaderField: "subscription-userinfo") {
            for pair in info.split(whereSeparator: { $0 == ";" || $0 == "," }) {
                let kv = pair.split(separator: "=", maxSplits: 1)
                guard kv.count == 2 else { continue }
                let key = kv[0].trimmingCharacters(in: .whitespaces).lowercased()
                let val = Int64(kv[1].trimmingCharacters(in: .whitespaces)) ?? 0
                switch key {
                case "upload": result.upload = val
                case "download": result.download = val
                case "total": result.total = val
                case "expire": result.expire = TimeInterval(val)
                default: break
                }
            }
        }
        if let cd = resp.value(forHTTPHeaderField: "content-disposition") {
            result.remoteName = filename(fromContentDisposition: cd)
        }
    }

    /// 从 Content-Disposition 解析文件名：filename*=UTF-8''<percent> 或 filename="..."。
    private static func filename(fromContentDisposition cd: String) -> String? {
        if let range = cd.range(of: "filename*=") {
            var v = String(cd[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            if let semi = v.firstIndex(of: ";") { v = String(v[..<semi]) }
            // 形如 UTF-8''%E7...
            if let tick = v.range(of: "''") { v = String(v[tick.upperBound...]) }
            return recoverUTF8(v.removingPercentEncoding ?? v)
        }
        if let range = cd.range(of: "filename=") {
            var v = String(cd[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            if let semi = v.firstIndex(of: ";") { v = String(v[..<semi]) }
            v = v.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            return recoverUTF8(v.removingPercentEncoding ?? v)
        }
        return nil
    }

    /// HTTP 头按 Latin-1 解码，若原始是 UTF-8 字节会变乱码；尝试按 Latin-1→UTF-8 还原。
    /// 正常 UTF-8 字符串（含中文）无法编成 Latin-1，会原样返回，故安全。
    private static func recoverUTF8(_ s: String) -> String {
        if let data = s.data(using: .isoLatin1), let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        return s
    }

    /// 依次尝试 base64 分享链接 / 原生 sing-box JSON / Clash YAML（含跟随 provider）。
    private static func parse(_ text: String, userAgent ua: String, timeoutSec: Int, proxyPort: Int?) async -> [ProxyNode]? {
        // 1) base64 / 分享链接
        let shareNodes = ShareLinkParser.parseSubscription(text)
        if !shareNodes.isEmpty { return dedup(shareNodes) }

        // 2) 原生 sing-box JSON 配置（最优）
        if SingBoxConfigParser.looksLikeJSON(text) {
            let sbNodes = SingBoxConfigParser.parseOutbounds(text)
            if !sbNodes.isEmpty { return dedup(sbNodes) }
        }

        // 3) Clash / Clash.Meta YAML（跟随 proxy-providers）
        if ClashYAMLParser.looksLikeClash(text) {
            var nodes = ClashYAMLParser.parseProxies(text)
            for providerURL in ClashYAMLParser.providerURLs(text) {
                if let (providerText, _) = try? await fetchText(providerURL, userAgent: ua, timeoutSec: timeoutSec, proxyPort: proxyPort) {
                    nodes += ClashYAMLParser.parseProxies(providerText)
                }
            }
            let result = dedup(nodes)
            if !result.isEmpty { return result }
        }
        return nil
    }

    private static func fetchText(_ urlString: String, userAgent: String, timeoutSec: Int = 60, proxyPort: Int? = nil) async throws -> (String, HTTPURLResponse) {
        guard let url = URL(string: urlString), url.scheme?.hasPrefix("http") == true else {
            throw KernelError.message(String(localized: "订阅链接无效"))
        }
        var req = URLRequest(url: url, timeoutInterval: TimeInterval(max(5, timeoutSec)))
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let session: URLSession
        if let port = proxyPort {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.connectionProxyDictionary = [
                kCFNetworkProxiesHTTPEnable as String: true,
                kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
                kCFNetworkProxiesHTTPPort as String: port,
                kCFNetworkProxiesHTTPSEnable as String: true,
                kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
                kCFNetworkProxiesHTTPSPort as String: port,
            ]
            session = URLSession(configuration: cfg)
        } else {
            session = URLSession.shared
        }
        // 走代理的自定义会话用完主动关连接（经 7890 时不留 TIME_WAIT）；共享会话不能 invalidate，跳过。
        defer { if proxyPort != nil { session.finishTasksAndInvalidate() } }
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw KernelError.message("HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        return (String(data: data, encoding: .utf8) ?? "", http)
    }

    /// 按出站内容去重（不同分组/provider 可能含重复节点）。
    private static func dedup(_ nodes: [ProxyNode]) -> [ProxyNode] {
        var seen = Set<String>()
        return nodes.filter { seen.insert($0.outboundJSON).inserted }
    }

    // MARK: 持久化

    private func load() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: fileURL) else { return }  // 文件不存在：正常空状态
        do {
            subscriptions = try decoder.decode([Subscription].self, from: data)
        } catch {
            // 文件存在但解码失败（损坏/字段不兼容）：备份原文件，避免随后的 save() 用空数据覆盖、订阅全丢
            Self.backupCorruptFile(fileURL)
        }
    }

    /// 把损坏的持久化文件备份为 *.corrupt，保留用户数据以便手工恢复，而不是被空状态静默覆盖。
    private static func backupCorruptFile(_ url: URL) {
        let backup = url.appendingPathExtension("corrupt")
        try? FileManager.default.removeItem(at: backup)
        try? FileManager.default.copyItem(at: url, to: backup)
    }


    private func save() {
        do {
            try FileManager.default.createDirectory(at: KernelPaths.supportDir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(subscriptions)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // 尽力而为
        }
    }

    private func loadSubSelection() {
        guard let data = try? Data(contentsOf: subSelectionURL),
              let id = try? JSONDecoder().decode(UUID.self, from: data) else { return }
        selectedSubscriptionID = id
    }

    private func saveSubSelection() {
        do {
            try FileManager.default.createDirectory(at: KernelPaths.supportDir, withIntermediateDirectories: true)
            guard let id = selectedSubscriptionID else {
                try? FileManager.default.removeItem(at: subSelectionURL)
                return
            }
            let data = try JSONEncoder().encode(id)
            try data.write(to: subSelectionURL, options: .atomic)
        } catch {
            // 尽力而为
        }
    }
}
