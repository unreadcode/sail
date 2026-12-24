import Foundation
import Observation

/// 当前出口 IP 信息。内核在跑时经本地混合端口查询（反映代理出口），否则直连（真实 IP）。
@MainActor
@Observable
final class IPInfo {
    static let shared = IPInfo()

    private(set) var ip: String?
    private(set) var location: String?
    private(set) var org: String?
    private(set) var loading = false
    private(set) var failed = false

    private init() {}

    private var scheduledTask: Task<Void, Never>?

    /// 开关系统代理 / TUN 之后延迟刷新一次（默认 5s，给内核与网络就绪时间）。
    /// 重复调用只保留最后一次：快速连续开关时不堆叠，只在最后一次操作后 5s 刷。
    func scheduleRefresh(after seconds: Double = 5) {
        scheduledTask?.cancel()
        scheduledTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, !Task.isCancelled else { return }
            await self.refresh()
        }
    }

    func refresh() async {
        guard !loading else { return }
        loading = true
        failed = false
        defer { loading = false }
        let proxyPort = KernelRunner.shared.isRunning ? SettingsStore.shared.mixedPort : nil
        if let r = await Self.fetch(proxyPort: proxyPort) {
            ip = r.ip; location = r.location; org = r.org
        } else {
            failed = true
        }
    }

    private struct Result { var ip: String; var location: String; var org: String }

    nonisolated private static func fetch(proxyPort: Int?) async -> Result? {
        let lang = (Bundle.main.preferredLocalizations.first ?? "en").hasPrefix("zh") ? "zh-CN" : "en"   // 该接口没有繁体
        guard let url = URL(string: "http://ip-api.com/json/?lang=\(lang)&fields=status,country,regionName,city,isp,org,query") else { return nil }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        if let port = proxyPort {
            cfg.connectionProxyDictionary = [
                kCFNetworkProxiesHTTPEnable as String: true,
                kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
                kCFNetworkProxiesHTTPPort as String: port,
                kCFNetworkProxiesHTTPSEnable as String: true,
                kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
                kCFNetworkProxiesHTTPSPort as String: port,
            ]
        } else {
            cfg.connectionProxyDictionary = [
                kCFNetworkProxiesHTTPEnable as String: false,
                kCFNetworkProxiesHTTPSEnable as String: false,
                kCFNetworkProxiesSOCKSEnable as String: false,
            ]
        }
        // 用完主动 invalidate：经 7890 的 keep-alive 连接由客户端主动关闭，TIME_WAIT 落在本机临时端口而非 7890，
        // 否则这条挂着的连接会在内核重启被杀时给 7890 留下 TIME_WAIT → 新内核 bind 失败（关 TUN 反复重启的源头）。
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, resp) = try? await session.data(for: URLRequest(url: url)),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (obj["status"] as? String) == "success" else { return nil }
        let ip = obj["query"] as? String ?? "—"
        let country = obj["country"] as? String ?? ""
        let city = obj["city"] as? String ?? ""
        let region = obj["regionName"] as? String ?? ""
        let loc = [country, city.isEmpty ? region : city].filter { !$0.isEmpty }.joined(separator: " · ")
        let org = (obj["isp"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (obj["org"] as? String) ?? ""
        return Result(ip: ip, location: loc.isEmpty ? String(localized: "未知") : loc, org: org)
    }
}
