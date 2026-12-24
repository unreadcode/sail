import Foundation
import Observation

/// 规则集下载。失败分两类：地址确定没有这个文件（重试也没用），和网络等临时问题。
enum RuleSetFetch {
    enum Result { case ok(Data), notFound(Int), failed(String) }

    nonisolated static func get(_ urlString: String, proxyPort: Int?) async -> Result {
        guard let url = URL(string: urlString) else { return .failed(String(localized: "URL 无效")) }
        let cfg = URLSessionConfiguration.ephemeral
        if let port = proxyPort {
            cfg.connectionProxyDictionary = [
                kCFNetworkProxiesHTTPEnable as String: true,
                kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
                kCFNetworkProxiesHTTPPort as String: port,
                kCFNetworkProxiesHTTPSEnable as String: true,
                kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
                kCFNetworkProxiesHTTPSPort as String: port,
            ]
        }
        cfg.timeoutIntervalForResource = 60   // 请求超时只管空闲时间，慢慢滴数据的服务器要靠它兜住
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }   // 用完主动关连接，经 7890 时不给它留 TIME_WAIT
        do {
            let (data, resp) = try await session.data(for: URLRequest(url: url, timeoutInterval: 30))
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            if code == 404 || code == 410 { return .notFound(code) }
            return (200..<300).contains(code) ? .ok(data) : .failed("HTTP \(code)")
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// sing-box 二进制规则集以 "SRS" 开头；限速页 / 错误页 / 半截下载不是。
    nonisolated static func isSRS(_ data: Data) -> Bool {
        // 不设更大的下限：只有一两个域名的分类不到 64 字节。截断由 probe 查出
        data.count > 4 && data.prefix(3).elementsEqual([0x53, 0x52, 0x53])
    }

    /// 让内核验一遍内容：截断、格式版本过新等问题都会让整份配置起不来。
    nonisolated static func probe(_ data: Data, format: String) async -> ConfigCheck.Outcome {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("sail-ruleset-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        guard (try? data.write(to: file)) != nil else { return .unavailable }
        return await ConfigCheck.run([
            "outbounds": [["type": "direct", "tag": "direct"]],
            "route": ["rule_set": [["type": "local", "tag": "probe", "format": format, "path": file.path]],
                      "rules": [["rule_set": ["probe"], "outbound": "direct"]]],
        ])
    }

    /// sing-box 源格式规则集：带 rules 数组的 JSON（严格解析；内核还允许注释和尾逗号，以 probe 为准）。
    nonisolated static func isSource(_ data: Data) -> Bool {
        ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["rules"] is [Any]
    }
}

/// 自定义规则（GeoSite / GeoIP / 规则集 URL）用到的规则集文件：由 app 下载、校验后以本地文件交给内核。
/// 不能让内核自己在启动时拉：任何一个 404 或节点不通都会让它直接 FATAL、整个代理起不来。
/// 文件还没下载好的规则暂不进配置；下载好后自动应用。已有文件每天更新一次，内核会自动重新加载。
@MainActor
@Observable
final class RuleSetFiles {
    static let shared = RuleSetFiles()

    struct Source: Hashable { let tag: String, url: String }
    enum State: Equatable { case downloading, failed(String) }

    /// 只含「没有可用文件」的规则集。
    private(set) var states: [String: State] = [:]

    private var nextTry: [String: Date] = [:]
    private var attempts: [String: Int] = [:]
    private var permanent: Set<String> = []   // 地址确定无效
    private var dirty = false
    private var loop: Task<Void, Never>?
    private var nap: Task<Void, Never>?
    private var applyPending = false
    private static let refreshInterval: TimeInterval = 24 * 3600

    private init() {}

    /// 该规则集的本地文件；没有 → nil。
    nonisolated static func local(_ tag: String) -> (url: URL, format: String)? {
        if let srs = GeoData.localRuleSet(tag) { return (srs, "binary") }
        let json = GeoData.dir.appendingPathComponent("\(tag).json")
        return FileManager.default.fileExists(atPath: json.path) ? (json, "source") : nil
    }

    /// 检查并下载需要的文件。内核启动完成、规则改动后调用。retryInvalid：连「地址无效」的也再试一次。
    func sync(retryInvalid: Bool = false) {
        nextTry = nextTry.filter { permanent.contains($0.key) && !retryInvalid }
        attempts = [:]
        dirty = true
        if KernelRunner.shared.isRunning {
            for s in RuleStore.shared.ruleSetSources where Self.local(s.tag) == nil && nextTry[s.tag] == nil { states[s.tag] = .downloading }
        }
        nap?.cancel()
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while let self {
                self.dirty = false
                if await self.pass() { await KernelRunner.shared.restartIfConfigChanged() }
                if self.dirty { continue }
                // 内核没在跑时没什么可做，等它启动后来叫醒
                let retry = KernelRunner.shared.isRunning ? self.nextTry.values.min() : nil
                let wake = retry.map { max($0.timeIntervalSinceNow, 5) } ?? 3600
                let nap = Task { _ = try? await Task.sleep(for: .seconds(min(wake, 3600))) }
                self.nap = nap
                await nap.value
            }
        }
    }

    /// 下载一轮；有规则集从「没有」变成「有」→ true（要重新生成配置）。
    private func pass() async -> Bool {
        let sources = RuleStore.shared.ruleSetSources
        let tags = Set(sources.map(\.tag))
        states = states.filter { tags.contains($0.key) }
        nextTry = nextTry.filter { tags.contains($0.key) }
        guard KernelRunner.shared.isRunning else { return false }
        let now = Date()
        let due = sources.filter { needsDownload($0.tag, now: now) && (nextTry[$0.tag] ?? .distantPast) <= now }
        guard !due.isEmpty else { return false }
        for s in due where Self.local(s.tag) == nil { states[s.tag] = .downloading }
        let port = await Self.proxyPort()
        await withTaskGroup(of: (String, URL?, RuleSetFetch.Result).self) { group in
            for s in due {
                group.addTask {
                    let old = Self.local(s.tag)?.url
                    return (s.tag, old, await Self.download(s, proxyPort: port))
                }
            }
            for await (tag, old, result) in group {
                let had = old != nil
                let reason: String
                switch result {
                case .ok:
                    states[tag] = nil
                    nextTry[tag] = nil
                    attempts[tag] = nil
                    permanent.remove(tag)
                    if Self.local(tag)?.url != old { applySoon() }   // 新到的，或换了格式（文件名变了）
                    continue
                case .notFound(let code):
                    permanent.insert(tag)
                    nextTry[tag] = Date().addingTimeInterval(Self.refreshInterval)
                    reason = String(localized: "地址不存在（HTTP \(code)），请检查名称或网址")
                case .failed(let message):
                    permanent.remove(tag)
                    let n = attempts[tag, default: 0]
                    attempts[tag] = n + 1
                    nextTry[tag] = Date().addingTimeInterval(min(30 * pow(2, Double(min(n, 7))), had ? 3600 : 300))
                    reason = message
                }
                guard !had else { continue }   // 旧文件继续用
                if states[tag] != .failed(reason) {
                    KernelRunner.shared.appendLogs([String(localized: "[启动] ⚠️ 规则集 \(tag) 下载失败，相关规则暂不生效：\(reason)")])
                }
                states[tag] = .failed(reason)
            }
        }
        defer { applyPending = false }
        return applyPending
    }

    /// 优先走固定经主选择器的下载入站：直连模式、兜底直连的订阅下，经混合端口会直连，GitHub 被墙就永远下不来。
    /// 没有节点、或 Mixin 换掉了入站时它不存在，退回混合端口。
    private static func proxyPort() async -> Int {
        let port = KernelRunner.fetchPort
        let ready = await Task.detached(priority: .utility) { KernelRunner.portListening(port) }.value
        return ready ? port : SettingsStore.shared.mixedPort
    }

    /// 个别地址很慢时，不让已经下载好的一直等它：过几秒还没下完就先应用一次。
    private func applySoon() {
        guard !applyPending else { return }
        applyPending = true
        Task {
            try? await Task.sleep(for: .seconds(5))
            guard applyPending else { return }
            applyPending = false
            await KernelRunner.shared.restartIfConfigChanged()
        }
    }

    /// 没有文件，或文件超过一天没更新。随 app 内置的分类由「更新规则集」负责，不在这里刷新。
    private func needsDownload(_ tag: String, now: Date) -> Bool {
        guard let file = Self.local(tag)?.url else { return true }
        guard Bundle.main.url(forResource: tag, withExtension: "srs") == nil else { return false }
        let modified = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
        return now.timeIntervalSince(modified ?? .distantPast) > Self.refreshInterval
    }

    /// 下载、校验并落盘。格式按内容判断，不看扩展名（网址常带查询参数）。
    nonisolated private static func download(_ s: Source, proxyPort: Int?) async -> RuleSetFetch.Result {
        let result = await RuleSetFetch.get(s.url, proxyPort: proxyPort)
        guard case .ok(let data) = result else { return result }
        let binary = RuleSetFetch.isSRS(data)
        // 源格式允许注释开头；网页以 < 开头，不会混进来
        guard binary || data.first(where: { !" \t\r\n".utf8.contains($0) }).map({ "{/#".utf8.contains($0) }) == true else {
            return .failed(String(localized: "返回内容不是有效的规则集"))
        }
        switch await RuleSetFetch.probe(data, format: binary ? "binary" : "source") {
        case .ok: break
        case .failed(let reason): return .failed(String(localized: "内核不接受这个规则集：\(reason)"))
        case .unavailable: guard binary || RuleSetFetch.isSource(data) else { return .failed(String(localized: "返回内容不是有效的规则集")) }
        }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: GeoData.dir, withIntermediateDirectories: true)
            try data.write(to: GeoData.dir.appendingPathComponent("\(s.tag).\(binary ? "srs" : "json")"), options: .atomic)
            // 换了格式：删掉旧的那份，免得仍被优先选用
            try? fm.removeItem(at: GeoData.dir.appendingPathComponent("\(s.tag).\(binary ? "json" : "srs")"))
            return result
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
