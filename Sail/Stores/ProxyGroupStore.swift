import Foundation
import Observation

/// 代理分组（出站 selector / url-test）的运行态：从内核 clash_api `/proxies` 读取，
/// selector 组支持手动切换（PUT /proxies/{group}），整组可一键测速（/proxies/{member}/delay）。
/// 分组本身由订阅的 proxy-groups 在规则模式 + 开启「应用订阅自带规则」时生成（见 ClashRuleImport / KernelRunner）。
@MainActor
@Observable
final class ProxyGroupStore {
    static let shared = ProxyGroupStore()

    struct Member: Identifiable, Equatable {
        let name: String
        var delay: Int?        // 最近一次延迟（ms）；nil = 未知 / 超时
        let isGroup: Bool      // 成员本身是不是另一个组（嵌套）
        var proto: String = "" // 协议类型（tuic/anytls/vless… 小写）；组成员为空
        var id: String { name }
    }

    struct Group: Identifiable, Equatable {
        enum Kind: Equatable { case selector, urltest }
        let name: String
        let kind: Kind
        var now: String        // 当前生效成员
        var members: [Member]
        var id: String { name }
    }

    private(set) var groups: [Group] = []
    /// 「走订阅」规则加载进来的其它订阅分组（规则编辑的分组去向里排除它们）。
    private(set) var subscriptionGroupNames: Set<String> = []
    private(set) var loaded = false
    private(set) var live = false                 // true=来自运行中内核的实时数据；false=离线读订阅持久化结构
    private(set) var testing: Set<String> = []   // 正在测速的组名

    /// 用户对各分组的手动选择，**按订阅分别记忆**（subID → {groupName: 成员 tag}）。
    /// 持久化：离线也能选、跨重启不丢、切回原订阅恢复其选择，且作为 makeConfig 里 selector 的 default。
    private var overridesBySub: [String: [String: String]] = [:]
    private static var overridesURL: URL { KernelPaths.supportDir.appendingPathComponent("group-selections.json") }

    /// 当前选中订阅的分组选择（makeConfig/groupOutbounds 与各处读取用）。
    var overrides: [String: String] { overridesBySub[subKey] ?? [:] }
    private var subKey: String { SubscriptionStore.shared.selectedSubscription?.id.uuidString ?? "default" }

    func overrides(for subscriptionID: UUID?) -> [String: String] {
        guard let subscriptionID else { return overridesBySub["default"] ?? [:] }
        return overridesBySub[subscriptionID.uuidString] ?? [:]
    }

    /// 当前订阅的主选择器组名：机场自带分组 → 其 MATCH 去向组；否则合成的 "Proxy"。
    /// url-test 永远只读自动，要钉节点请切其父 selector（合成模式下即 Proxy）。
    /// 与 makeConfig 同一套拓扑算出；构建较慢，随 loadPersisted / refreshSubscriptionGroupNames 更新，不现算。
    private(set) var masterGroupName = ProxyTopology.masterTag

    private init() { loadOverrides() }

    private func loadOverrides() {
        guard let data = try? Data(contentsOf: Self.overridesURL) else { return }
        if let dict = try? JSONDecoder().decode([String: [String: String]].self, from: data) {
            overridesBySub = dict                                   // 新格式：按订阅
        } else if let flat = try? JSONDecoder().decode([String: String].self, from: data) {
            overridesBySub["default"] = flat                        // 旧格式迁移到 default 桶
        }
    }

    private func setOverride(_ group: String, _ member: String) {
        overridesBySub[subKey, default: [:]][group] = member
        saveOverrides()
    }


    private func saveOverrides() {
        try? FileManager.default.createDirectory(at: KernelPaths.supportDir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(overridesBySub) {
            try? data.write(to: Self.overridesURL, options: .atomic)
        }
    }

    private var port: Int { TrafficMonitor.apiPort }

    /// 本地 clash_api 不能走系统代理（否则请求被塞进 Sail 自己），显式绕过。
    nonisolated private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: false,
            kCFNetworkProxiesHTTPSEnable as String: false,
            kCFNetworkProxiesSOCKSEnable as String: false,
        ]
        return URLSession(configuration: cfg)
    }()

    /// 测速单独用一个会话：不通的节点会占着连接直到超时，不能让切换节点、列表刷新跟着排队。
    nonisolated private static let delaySession: URLSession = {
        let cfg = session.configuration
        cfg.httpMaximumConnectionsPerHost = 16
        return URLSession(configuration: cfg)
    }()
    nonisolated private static let delayConcurrency = 8

    // MARK: 拉取

    func refresh() async {
        guard KernelRunner.shared.isRunning else {
            loadPersisted()   // 内核没跑：展示订阅持久化的分组结构（无延迟、不可切换）
            return
        }
        guard let raw = await Self.fetchProxies(port: port) else { return }  // 内核刚起、clash_api 未应答：保留现状不清空
        // 顺序只在首屏按内核出站顺序（= 订阅定义顺序）定一次，之后固定，不每帧重排
        let order = (raw["GLOBAL"] as? [String: Any])?["all"] as? [String] ?? []
        applyKeepingOrder(Self.parse(raw), firstLoadOrder: order)
        live = true
        loaded = true
    }

    /// 把新解析的分组并入现有列表：顺序一旦确定就固定。首屏按 firstLoadOrder 排一次；
    /// 之后轮询只就地更新内容、新增排末尾、消失的移除——不再排序，省开销也不闪动。
    private func applyKeepingOrder(_ fresh: [Group], firstLoadOrder order: [String]) {
        let next: [Group]
        if groups.isEmpty {
            next = Self.orderGroups(fresh, by: order)
        } else {
            let byName = Dictionary(fresh.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
            var merged = groups.compactMap { byName[$0.name] }                 // 维持现有顺序
            let existing = Set(groups.map(\.name))
            let newOnes = fresh.filter { !existing.contains($0.name) }         // 新增的按定义顺序接在末尾（parse 本身无序）
            merged += Self.orderGroups(newOnes, by: order)
            next = merged
        }
        if next != groups { groups = next }
    }

    /// 离线加载：从「选中订阅」的节点 + 自带 proxy-groups（或合成的 Proxy/Auto）构建分组结构。
    /// 用 ProxyTopology（与 makeConfig 同一套），保证成员名、主选择器与运行态一致。
    func loadPersisted() {
        guard let topo = persistedTopology() else {
            if !groups.isEmpty { groups = [] }
            masterGroupName = ProxyTopology.masterTag
            live = false; loaded = true
            return
        }
        var parsed = Self.parsePersisted(topo.groupOutbounds, protoByTag: topo.protoByTag)
        // 带上临时实例测出的延迟：离线列表每 2 秒重建一次，不带就一闪而过
        var delays: [String: Int?] = [:]
        for (tag, node) in topo.nodeByTag {
            if case .ok(let ms) = LatencyTester.shared.result(for: node) { delays[tag] = ms }
        }
        if !delays.isEmpty {
            let mappings = parsed.map { Self.leafNamesByTopMember(for: $0, in: parsed) }
            for gi in parsed.indices {
                let best = Self.aggregate(results: delays, by: mappings[gi])
                for mi in parsed[gi].members.indices { parsed[gi].members[mi].delay = best[parsed[gi].members[mi].name] ?? nil }
            }
        }
        if parsed != groups { groups = parsed }
        if topo.extraGroupTags != subscriptionGroupNames { subscriptionGroupNames = topo.extraGroupTags }
        if topo.master != masterGroupName { masterGroupName = topo.master }
        live = false; loaded = true
    }

    /// 重算「走订阅」加载进来的分组名和主选择器（内核运行时分组来自 clash_api，不经 loadPersisted，规则编辑打开时调用）。
    func refreshSubscriptionGroupNames() {
        let topo = persistedTopology()
        let tags = topo?.extraGroupTags ?? []
        if tags != subscriptionGroupNames { subscriptionGroupNames = tags }
        let master = topo?.master ?? ProxyTopology.masterTag
        if master != masterGroupName { masterGroupName = master }
    }

    /// 按持久化数据离线构建拓扑（与 makeConfig 同参）；无当前订阅或无节点 → nil。
    private func persistedTopology() -> ProxyTopology.Result? {
        guard let sub = SubscriptionStore.shared.selectedSubscription, !sub.nodes.isEmpty else { return nil }
        let imported = SettingsStore.shared.importSubscriptionRules
            ? ClashRuleImport.importedRoute(dir: SubscriptionStore.subrulesDir(sub.id)) : nil
        let hasAirportGroups = !(imported?.groups.isEmpty ?? true)
        let topo = ProxyTopology.build(
            nodes: sub.nodes,
            importedGroups: hasAirportGroups ? imported!.groups : [],
            importedFinal: hasAirportGroups ? imported!.final : nil,
            overrides: overrides,
            dialer: SubscriptionStore.shared.dialerNode(for: sub),
            extras: SubscriptionStore.shared.ruleTargetSubscriptions(excluding: sub.id),
            currentSubscriptionID: sub.id,
            rejected: Set(KernelRunner.shared.rejectedNodes.keys),
            healthCheckURL: SettingsStore.shared.latencyTestURL)
        return topo
    }

    /// 把 groupOutbounds 产出的 selector/url-test 出站字典解析成 Group（离线：无延迟，now 取 default/首个）。
    nonisolated private static func parsePersisted(_ groupOuts: [[String: Any]], protoByTag: [String: String]) -> [Group] {
        let groupTags = Set(groupOuts.compactMap { $0["tag"] as? String })
        let result: [Group] = groupOuts.compactMap { o in
            guard let tag = o["tag"] as? String, let type = (o["type"] as? String)?.lowercased() else { return nil }
            let kind: Group.Kind = (type == "selector") ? .selector : .urltest
            let memberTags = (o["outbounds"] as? [String]) ?? []
            let now = (o["default"] as? String) ?? memberTags.first ?? ""
            let members = memberTags.map { Member(name: $0, delay: nil, isGroup: groupTags.contains($0), proto: protoByTag[$0] ?? "") }
            return Group(name: tag, kind: kind, now: now, members: members)
        }
        return result   // groupOuts 已是 route.json 里 r.groups 的定义顺序，保持不动
    }

    nonisolated private static func fetchProxies(port: Int) async -> [String: Any]? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/proxies") else { return nil }
        let req = ClashAPI.request(url, timeout: 4)
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let proxies = obj["proxies"] as? [String: Any] else { return nil }
        return proxies
    }

    nonisolated private static func parse(_ proxies: [String: Any]) -> [Group] {
        func lastDelay(_ name: String) -> Int? {
            guard let p = proxies[name] as? [String: Any],
                  let hist = p["history"] as? [[String: Any]],
                  let d = hist.last?["delay"] as? Int, d > 0 else { return nil }
            return d
        }
        let nonProto: Set<String> = ["selector", "urltest", "fallback", "loadbalance", "direct", "block", "dns", "reject"]
        func isGroup(_ name: String) -> Bool {
            guard let p = proxies[name] as? [String: Any],
                  let t = (p["type"] as? String)?.lowercased() else { return false }
            return ["selector", "urltest", "fallback", "loadbalance"].contains(t)
        }
        func protoOf(_ name: String) -> String {   // 协议类型（组/特殊出站返回空）
            guard let p = proxies[name] as? [String: Any],
                  let t = (p["type"] as? String)?.lowercased(), !nonProto.contains(t) else { return "" }
            return t
        }
        var result: [Group] = []
        for (name, v) in proxies {
            guard name != "GLOBAL",
                  let p = v as? [String: Any],
                  let typeStr = (p["type"] as? String)?.lowercased() else { continue }
            let kind: Group.Kind
            switch typeStr {
            case "selector": kind = .selector
            case "urltest", "fallback", "loadbalance": kind = .urltest
            default: continue
            }
            let all = (p["all"] as? [String]) ?? []
            let members = all.map { Member(name: $0, delay: lastDelay($0), isGroup: isGroup($0), proto: protoOf($0)) }
            result.append(Group(name: name, kind: kind, now: (p["now"] as? String) ?? "", members: members))
        }
        return result   // 不在此排序：顺序由 refresh 首屏定一次后固定（见 applyKeepingOrder）
    }

    /// 按给定顺序（内核出站顺序 = 订阅 proxy-groups 定义顺序）排列分组；不在表中的稳定排末尾。
    nonisolated private static func orderGroups(_ groups: [Group], by order: [String]) -> [Group] {
        guard !order.isEmpty else { return groups }
        var index: [String: Int] = [:]
        for (i, tag) in order.enumerated() where index[tag] == nil { index[tag] = i }
        return groups.enumerated().sorted {
            let ia = index[$0.element.name] ?? Int.max
            let ib = index[$1.element.name] ?? Int.max
            return ia != ib ? ia < ib : $0.offset < $1.offset
        }.map(\.element)
    }

    // MARK: 切换 selector

    /// 手动切换 selector 成员。url-test 只读自动（sing-box / clash_api 不支持手动切），直接忽略。
    /// 要钉住自动组里的某节点，请切其父 selector（合成模式下即 Proxy，成员含 Auto + 全部节点）。
    func select(_ group: Group, _ member: String) async {
        guard group.kind == .selector else { return }
        guard group.now != member else { return }
        setOverride(group.name, member)                          // 持久化选择（离线也记住，配置生成时作 selector default）
        if let i = groups.firstIndex(where: { $0.id == group.id }) {
            groups[i].now = member                               // 立即反映
        }
        if KernelRunner.shared.runState != .stopped { await applyLive(group.name, member) }   // 运行时即时切，无需重启
        await refresh()
    }

    /// 把选择切到运行中的内核。几次都不成就重启内核套用：选择已经保存，不能界面和实际不一致。
    private func applyLive(_ group: String, _ member: String) async {
        for attempt in 0..<3 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(500)) }
            guard overrides[group] == member else { return }   // 期间又选了别的
            guard KernelRunner.shared.isRunning else { break } // 正在启停：排到启动完成后再比对配置
            if await Self.put(port: port, group: group, name: member) {
                KernelRunner.shared.noteHotSwitch(group: group, member: member)
                RuleSetFiles.shared.sync()   // 之前可能是节点不通才没下载成，换了节点马上再试
                return
            }
        }
        await KernelRunner.shared.restartIfConfigChanged()
    }

    nonisolated private static func put(port: Int, group: String, name: String) async -> Bool {
        let enc = group.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? group
        guard let url = URL(string: "http://127.0.0.1:\(port)/proxies/\(enc)") else { return false }
        var req = ClashAPI.request(url, timeout: 5)
        req.httpMethod = "PUT"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["name": name])
        guard let (_, resp) = try? await session.data(for: req),
              let code = (resp as? HTTPURLResponse)?.statusCode else { return false }
        return code == 204 || code == 200
    }

    // MARK: 整组测速

    /// 自动延迟检查：测主选择器组（覆盖当前订阅的可用节点）。
    func testMaster() async {
        await refresh()   // 还没打开过分组页时列表是空的
        refreshSubscriptionGroupNames()
        guard let group = groups.first(where: { $0.name == masterGroupName }) else { return }
        await testGroup(group)
    }

    func testGroup(_ group: Group) async {
        guard !testing.contains(group.name) else { return }
        testing.insert(group.name)
        defer { testing.remove(group.name) }

        // 内核没跑：测速不需要主内核——把成员映射回订阅节点，走 LatencyTester 冷路径（临时实例）。
        guard live else { await testGroupOffline(group); return }

        let timeout = SettingsStore.shared.latencyTimeoutMs
        let testURL = SettingsStore.shared.latencyTestURL
        let namesByMember = Self.leafNamesByTopMember(for: group, in: groups)
        let names = namesByMember.flatMap(\.leaves).uniqued()
        guard !names.isEmpty else { return }
        let port = self.port
        let results: [String: Int?] = await withTaskGroup(of: (String, Int?).self) { tg in
            // 限并发：请求的超时从发出算起，一次全发出去，排在后面的好节点会在队列里就超时
            var rest = names.makeIterator()
            func next() {
                guard let n = rest.next() else { return }
                tg.addTask { (n, await Self.delayBest(port: port, name: n, testURL: testURL, timeoutMs: timeout)) }
            }
            for _ in 0..<Self.delayConcurrency { next() }
            var acc: [String: Int?] = [:]
            for await r in tg { acc[r.0] = r.1; next() }
            return acc
        }
        applyDelayResults(for: group.name, leafResults: results, mapping: namesByMember)
        await refresh()   // url-test 组测速后会自动改 now，刷新拿到最新选择
        applyDelayResults(for: group.name, leafResults: results, mapping: namesByMember)
    }

    /// 内核未运行时的整组测速：递归展开嵌套组到真实节点，交给 LatencyTester
    /// 冷路径（独立临时 sing-box 实例测、与主内核无关），完成后把延迟聚合写回当前组成员。
    private func testGroupOffline(_ group: Group) async {
        guard let tagToNode = persistedTopology()?.nodeByTag else { return }
        let namesByMember = Self.leafNamesByTopMember(for: group, in: groups)
        let leafTags = namesByMember.flatMap(\.leaves).uniqued()
        let pairs = leafTags.compactMap { tag -> (tag: String, node: ProxyNode)? in
            guard let node = tagToNode[tag] else { return nil }
            return (tag, node)
        }
        guard !pairs.isEmpty else { return }
        await LatencyTester.shared.testAll(pairs.map { $0.node })
        let results: [String: Int?] = Dictionary(uniqueKeysWithValues: pairs.map { tag, node in
            let ms: Int?
            switch LatencyTester.shared.result(for: node) {
            case .ok(let value): ms = value
            case .timeout: ms = nil
            default: ms = nil
            }
            return (tag, ms)
        })
        applyDelayResults(for: group.name, leafResults: results, mapping: namesByMember)
    }

    private func applyDelayResults(
        for groupName: String,
        leafResults results: [String: Int?],
        mapping namesByMember: [(top: String, leaves: [String])]
    ) {
        // 先用聚合延迟更新目标组的顶层成员（嵌套组显示其所有叶子节点的最小延迟）
        if let gi = groups.firstIndex(where: { $0.id == groupName }) {
            let aggregated = Self.aggregate(results: results, by: namesByMember)
            for mi in groups[gi].members.indices {
                let name = groups[gi].members[mi].name
                guard aggregated.keys.contains(name) else { continue }
                groups[gi].members[mi].delay = aggregated[name] ?? nil
            }
        }
        // 再用原始叶子结果更新所有组中的真实节点成员（非嵌套组的成员）
        // 注意：只更新非组成员，避免覆盖上面写入的聚合延迟
        let groupNames = Set(groups.map { $0.name })
        for gi in groups.indices {
            for mi in groups[gi].members.indices {
                let member = groups[gi].members[mi]
                // 跳过嵌套组成员，只更新真实节点
                guard !member.isGroup, !groupNames.contains(member.name) else { continue }
                if let result = results[member.name] {
                    groups[gi].members[mi].delay = result
                }
            }
        }
    }

    private static func leafNamesByTopMember(for group: Group, in groups: [Group]) -> [(top: String, leaves: [String])] {
        let byName = Dictionary(groups.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        func leaves(from member: Member, visiting: Set<String>) -> [String] {
            if member.isGroup, let nested = byName[member.name] {
                guard !visiting.contains(nested.name) else { return [] }
                var nextVisiting = visiting
                nextVisiting.insert(nested.name)
                return nested.members.flatMap { leaves(from: $0, visiting: nextVisiting) }
            }
            return SpecialOutbound.isSpecial(member.name) ? [] : [member.name]
        }
        return group.members.map { member in
            (top: member.name, leaves: leaves(from: member, visiting: [group.name]).uniqued())
        }
    }

    private static func aggregate(results: [String: Int?], by mapping: [(top: String, leaves: [String])]) -> [String: Int?] {
        Dictionary(mapping.map { item in
            let values = item.leaves.compactMap { leaf -> Int? in
                guard let result = results[leaf] else { return nil }
                return result
            }
            return (item.top, values.min())
        }, uniquingKeysWith: { a, _ in a })
    }

    /// 连测 3 次取最小（与单节点/离线一致）：首发常含冷启动握手，取最小更接近真实延迟。超时即止。
    nonisolated private static func delayBest(port: Int, name: String, testURL: String, timeoutMs: Int) async -> Int? {
        var best: Int?
        for _ in 0..<3 {
            guard let ms = await delay(port: port, name: name, testURL: testURL, timeoutMs: timeoutMs) else { break }
            best = min(best ?? ms, ms)
        }
        return best
    }

    nonisolated private static func delay(port: Int, name: String, testURL: String, timeoutMs: Int) async -> Int? {
        let enc = name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? name
        let urlEnc = testURL.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? testURL
        guard let url = URL(string: "http://127.0.0.1:\(port)/proxies/\(enc)/delay?timeout=\(timeoutMs)&url=\(urlEnc)") else { return nil }
        let req = ClashAPI.request(url, timeout: Double(timeoutMs) / 1000 + 3)
        guard let (data, resp) = try? await delaySession.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ms = obj["delay"] as? Int else { return nil }
        return ms
    }
}
