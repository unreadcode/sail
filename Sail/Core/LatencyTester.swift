import Foundation
import Observation

/// 节点延迟测试。两条路径：
/// - 热路径：测「当前选中节点」且主内核在跑时，直接用运行中内核的 clash_api（连接已温）；
/// - 冷路径：其余情况临时起一个带相关节点 + clash_api 的 sing-box 实例（独立进程/端口/无入站）。
/// 两条路径都对 /proxies/{tag}/delay 连测多次取最小，规避冷启动握手把数值拉高。
@MainActor
@Observable
final class LatencyTester {
    static let shared = LatencyTester()

    enum Result: Equatable, Sendable {
        case testing
        case ok(Int)   // 毫秒
        case timeout
    }

    /// key = node.outboundJSON（稳定标识）
    private(set) var results: [String: Result] = [:]
    private(set) var running = false

    private init() {}

    func result(for node: ProxyNode) -> Result? { results[node.outboundJSON] }

    func testAll(_ nodes: [ProxyNode]) async { await runTest(nodes) }
    func testOne(_ node: ProxyNode) async { await runTest([node]) }

    // MARK: 自动延迟检查

    private var autoTask: Task<Void, Never>?

    /// 按设置开关与间隔，周期性自动测当前订阅的节点延迟。
    func restartAuto() {
        autoTask?.cancel()
        autoTask = nil
        guard SettingsStore.shared.autoLatencyCheck else { return }
        autoTask = Task { [weak self] in
            while !Task.isCancelled {
                let interval = max(10, SettingsStore.shared.latencyIntervalSec)
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled, let self else { break }
                if KernelRunner.shared.isRunning {
                    await ProxyGroupStore.shared.testMaster()   // 经运行中的内核测，结果直接出现在分组列表里
                } else if !self.running, let nodes = SubscriptionStore.shared.selectedSubscription?.nodes, !nodes.isEmpty {
                    await self.testAll(nodes)
                }
            }
        }
    }

    private func runTest(_ nodes: [ProxyNode]) async {
        guard !running, !nodes.isEmpty else { return }
        running = true
        defer { running = false }

        for node in nodes { results[node.outboundJSON] = .testing }
        let timeoutMs = SettingsStore.shared.latencyTimeoutMs

        // 临时实例测速：组装临时配置，每个节点 tag = n{i} + clash_api（无入站），与主内核无关。
        // （不再走「运行中内核测当前节点」热路径：新模型下出站按节点 tag 命名、无单一 "proxy" 出站。
        //  分组页整组测速另走运行中 clash_api 的 /proxies/{tag}/delay，见 ProxyGroupStore。）
        // 链式节点（detour 指向前置节点）会把前置一并补进临时实例（tag d{k}），测的是整条链。
        let store = SubscriptionStore.shared
        let pool = store.selectedSubscription?.nodes ?? []
        let dialer = store.dialerNode(for: store.selectedSubscription)
        // 一个内核不认的节点会让整个临时实例起不来、全部误报超时 → 先校验，坏节点换成占位（测出来就是超时）
        func build() -> [[String: Any]] {
            ProxyTopology.standaloneOutbounds(nodes, pool: pool, dialer: dialer,
                                              rejected: Set(KernelRunner.shared.rejectedNodes.keys))
                + [["type": "direct", "tag": "direct"]]
        }
        var outbounds = build()
        if case .failed = await ConfigCheck.run(["outbounds": outbounds]) {
            let bad = await ConfigCheck.badOutbounds(outbounds)
            guard KernelRunner.shared.rejectNodes(bad.map { (outbounds[$0.key], $0.value) }) else { markTimeout(nodes); return }
            outbounds = build()
        }
        // 每次申请一个空闲端口：固定端口会在连续测速（手动+自动）时与上一实例撞，导致 clash_api 起不来 → 全部误报超时。
        let apiPort = ClashAPI.freePort()
        let config: [String: Any] = [
            "log": ["level": "error"],
            // 测速 URL 解析按配置策略（默认 ipv4_only）：否则可能解析到 AAAA、
            // 经代理走 IPv6 连不通而一直等到超时。
            "dns": ["strategy": SettingsStore.shared.dnsStrategy],
            "outbounds": outbounds,
            "experimental": ["clash_api": ClashAPI.config(port: apiPort)],
        ]

        guard let data = try? JSONSerialization.data(withJSONObject: config) else {
            markTimeout(nodes); return
        }
        let cfgURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("sail-latency-\(UUID().uuidString).json")
        let proc = Process()
        current = (proc, cfgURL)
        defer {
            try? FileManager.default.removeItem(at: cfgURL)
            current = nil
        }
        do { try data.write(to: cfgURL) } catch { markTimeout(nodes); return }

        proc.executableURL = KernelPaths.binary
        proc.arguments = ["run", "-c", cfgURL.path]
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        do { try proc.run() } catch { markTimeout(nodes); return }
        defer {
            proc.terminate()
            if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
            proc.waitUntilExit()   // 回收进程，确保端口释放、不留僵尸，避免影响下一次测速
        }

        // 等 clash_api 就绪（最多 ~3s）
        var ready = false
        for _ in 0..<20 {
            if await Self.apiReady(port: apiPort) { ready = true; break }
            try? await Task.sleep(for: .milliseconds(150))
        }
        guard ready else { markTimeout(nodes); return }

        // 并发测速（限并发，避免一次性打满）
        let port = apiPort, url = SettingsStore.shared.latencyTestURL
        await withTaskGroup(of: (Int, Result).self) { group in
            var next = 0
            let limit = min(8, nodes.count)
            func schedule() {
                guard next < nodes.count else { return }
                let i = next; next += 1
                group.addTask { (i, await Self.delayBest(tag: "n\(i)", port: port, testURL: url, timeoutMs: timeoutMs)) }
            }
            for _ in 0..<limit { schedule() }
            for await (i, res) in group {
                results[nodes[i].outboundJSON] = res
                schedule()
            }
        }
    }

    // MARK: 收尾

    private var current: (proc: Process, cfg: URL)?

    /// app 退出：挂起的测速任务不会再恢复，临时内核和它的配置（含节点密码）得在这里清掉。
    func terminateForAppExit() {
        guard let current else { return }
        if current.proc.isRunning { kill(current.proc.processIdentifier, SIGKILL); current.proc.waitUntilExit() }
        try? FileManager.default.removeItem(at: current.cfg)
    }

    /// 清掉上次崩溃 / 被强杀时遗留的临时内核与配置。仅在启动时、第一次测速之前调用。
    nonisolated static func cleanLeftovers() {
        let dir = FileManager.default.temporaryDirectory
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        p.arguments = ["-f", dir.appendingPathComponent("sail-latency-").path]
        if (try? p.run()) != nil { p.waitUntilExit() }
        for f in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        where f.lastPathComponent.hasPrefix("sail-latency-") { try? FileManager.default.removeItem(at: f) }
    }

    private func markTimeout(_ nodes: [ProxyNode]) {
        for node in nodes { results[node.outboundJSON] = .timeout }
    }

    // MARK: - clash_api 调用（后台）

    /// 专用会话：显式绕过系统代理，否则连接中（系统代理已指向 Sail）时，
    /// 对本地 clash_api 的请求会被塞进代理而全部失败。
    nonisolated private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: false,
            kCFNetworkProxiesHTTPSEnable as String: false,
            kCFNetworkProxiesSOCKSEnable as String: false,
        ]
        return URLSession(configuration: cfg)
    }()

    nonisolated private static func apiReady(port: Int) async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/version") else { return false }
        let req = ClashAPI.request(url, timeout: 2)
        guard let (_, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return false }
        return true
    }

    /// 连测次数，取最小值：第一发常含冷启动握手，后几发连接已温。
    nonisolated private static let tries = 3

    /// 连测多次取最小值；一旦某次超时/失败就停止（避免 N×超时的漫长等待）。
    nonisolated private static func delayBest(tag: String, port: Int, testURL: String, timeoutMs: Int) async -> Result {
        var best: Int?
        for _ in 0..<tries {
            if case .ok(let ms) = await delay(tag: tag, port: port, testURL: testURL, timeoutMs: timeoutMs) {
                best = min(best ?? ms, ms)
            } else {
                break   // 超时/失败不再重试
            }
        }
        if let best { return .ok(best) }
        return .timeout
    }

    nonisolated private static func delay(tag: String, port: Int, testURL: String, timeoutMs: Int) async -> Result {
        let encoded = testURL.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? testURL
        let tagEnc = tag.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? tag
        guard let url = URL(string: "http://127.0.0.1:\(port)/proxies/\(tagEnc)/delay?timeout=\(timeoutMs)&url=\(encoded)") else {
            return .timeout
        }
        let req = ClashAPI.request(url, timeout: Double(timeoutMs) / 1000 + 3)
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ms = obj["delay"] as? Int else {
            return .timeout
        }
        return .ok(ms)
    }
}
