import Foundation

/// 出站拓扑构建：把「选中订阅的节点 + 订阅自带 proxy-groups（或合成的默认组）」统一构建成
/// sing-box 出站数组 + 主选择器 tag。`KernelRunner.makeConfig`（运行配置）与
/// `ProxyGroupStore`（离线分组展示）共用同一套，保证运行态与离线态、配置与 UI 完全一致。
///
/// 核心原则：**分组永远存在，与路由模式 / 导入开关解耦**（对齐 Clash Verge / sing-box 官方）。
/// - 订阅自带 proxy-groups（已转换落盘到 route.json）→ 用机场原组，主选择器 = MATCH 去向组。
/// - 否则 → 合成 `Proxy`(selector, 含 `Auto` + 全部节点) + `Auto`(urltest, 全部节点)，主选择器 = `Proxy`。
enum ProxyTopology {
    /// 合成模式的主选择器 / 自动组 tag（机场模式用机场原组名，不走这俩）。
    nonisolated static let masterTag = "Proxy"
    nonisolated static let autoTag = "Auto"

    /// 正则表达式缓存（跨调用复用，避免重复编译相同 filter 模式）
    nonisolated(unsafe) private static var regexCache: [String: NSRegularExpression] = [:]

    /// LRU 双向链表节点（用 key 连接，避免引用类型在 Swift 并发检查下产生 actor 隔离 warning）。
    private struct LRUEntry {
        let key: String
        var prev: String?
        var next: String?
    }

    /// LRU 访问顺序跟踪（双向链表 + 字典，O(1) 访问和更新）
    nonisolated(unsafe) private static var lruHead: String? = nil  // 最旧
    nonisolated(unsafe) private static var lruTail: String? = nil  // 最新
    nonisolated(unsafe) private static var lruNodes: [String: LRUEntry] = [:]  // key -> 链表节点

    nonisolated private static let regexCacheLock = NSLock()
    nonisolated private static let regexCacheMaxSize = 50

    /// 验证正则模式复杂度，防止 ReDoS 攻击
    nonisolated private static func isRegexSafe(_ pattern: String) -> Bool {
        // 1. 拒绝反向引用（极高 ReDoS 风险）
        // 反向引用会导致回溯复杂度指数级增长，如 (a*)\\1+
        if pattern.contains("\\1") || pattern.contains("\\2") ||
           pattern.contains("\\3") || pattern.contains("\\4") {
            return false
        }

        // 2. 增强嵌套量词检测（ReDoS 的主要来源）
        let nestedPatterns = [
            #"\([^)]*[+*?]\)[+*?{]"#,        // 捕获组后量词: (a+)+
            #"\(\?:[^)]*[+*?]\)[+*?{]"#,     // 非捕获组后量词: (?:a+)+
            #"\|[^)]*[+*?]\)[+*?{]"#,        // 交替分支内量词: (a|b+)+
        ]
        for patternStr in nestedPatterns {
            if let re = try? NSRegularExpression(pattern: patternStr),
               re.firstMatch(in: pattern, range: NSRange(pattern.startIndex..., in: pattern)) != nil {
                return false
            }
        }

        // 3. 允许 Clash/Stash 常见的地区筛选 + 排除订阅信息正则；过长模式仍拒绝。
        if pattern.count > 1024 {
            return false
        }

        // 4. 拒绝超过 3 层嵌套的括号（复杂度指标）
        var depth = 0, maxDepth = 0
        for ch in pattern {
            if ch == "(" { depth += 1; maxDepth = max(maxDepth, depth) }
            else if ch == ")" { depth -= 1 }
        }
        if maxDepth > 3 {
            return false
        }

        return true
    }

    /// 从 LRU 链表中移除节点
    nonisolated private static func removeLRUNode(_ key: String) {
        guard let node = lruNodes[key] else { return }
        if let prev = node.prev {
            lruNodes[prev]?.next = node.next
        } else {
            lruHead = node.next
        }

        if let next = node.next {
            lruNodes[next]?.prev = node.prev
        } else {
            lruTail = node.prev
        }

        lruNodes[key]?.prev = nil
        lruNodes[key]?.next = nil
    }

    /// 将节点移到 LRU 链表末尾（标记为最新访问）
    nonisolated private static func moveToTail(_ key: String) {
        if key == lruTail { return }  // 已在末尾

        removeLRUNode(key)

        // 追加到末尾
        lruNodes[key]?.prev = lruTail
        lruNodes[key]?.next = nil
        if let tail = lruTail {
            lruNodes[tail]?.next = key
        }
        lruTail = key

        if lruHead == nil {
            lruHead = key
        }
    }

    /// 添加新节点到 LRU 链表末尾
    nonisolated private static func addToTail(_ key: String) {
        lruNodes[key] = LRUEntry(key: key, prev: lruTail, next: nil)
        if let tail = lruTail {
            lruNodes[tail]?.next = key
        }
        lruTail = key

        if lruHead == nil {
            lruHead = key
        }
    }

    nonisolated private static func cachedRegex(_ pattern: String) -> NSRegularExpression? {
        regexCacheLock.lock()
        defer { regexCacheLock.unlock() }

        // 安全检查：拒绝可能导致 ReDoS 的模式
        guard isRegexSafe(pattern) else {
            return nil
        }

        if let cached = regexCache[pattern] {
            // O(1) 更新访问顺序（移到末尾）
            if lruNodes[pattern] != nil {
                moveToTail(pattern)
            }
            return cached
        }

        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }

        // 真正的 LRU：超过容量时删除最少使用的（链表头部）
        if regexCache.count >= regexCacheMaxSize, let oldest = lruHead {
            removeLRUNode(oldest)
            regexCache.removeValue(forKey: oldest)
            lruNodes.removeValue(forKey: oldest)
        }

        regexCache[pattern] = re
        addToTail(pattern)
        return re
    }

    struct Result {
        /// 节点出站 + 组出站（不含 direct，调用方自行追加）。
        var outbounds: [[String: Any]]
        /// 主选择器 tag：route.final / 「走代理」去向。无节点时为 "direct"。
        var master: String
        /// 仅组出站（供离线 UI 解析成 Group）。
        var groupOutbounds: [[String: Any]]
        /// 节点 tag → 协议类型（离线给成员标协议用）。
        var protoByTag: [String: String]
        /// 是否有可用节点（hasProxy）。
        var hasNodes: Bool
        /// 「走订阅」规则用：订阅 ID → 该订阅分组 tag（当前订阅 → 主选择器）。
        var subscriptionTags: [UUID: String] = [:]
        /// 其它订阅合成的分组 tag（规则编辑里不应再当「分组去向」选，它们只因被规则引用才存在）。
        var extraGroupTags: Set<String> = []
    }

    /// 被「走订阅」规则引用的其它订阅（多订阅分流）：其节点以「订阅名 · 节点名」加入，
    /// 合成 `订阅名`(selector, 含自动 + 全部节点) + `订阅名 · 自动`(urltest)，规则去向指向 selector。
    struct ExtraSubscription {
        var id: UUID
        var name: String
        var nodes: [ProxyNode]
    }

    /// 构建出站拓扑。
    /// - nodes: 选中订阅的节点
    /// - importedGroups: route.json 里的 groups（机场自带，已转换）；空 → 合成默认组
    /// - importedFinal: route.json 的 final（机场 MATCH 去向，= 主选择器组）
    /// - overrides: 各组的手动选择（groupName → memberTag），作 selector 的 default
    /// - dialer: 用户设的前置节点（可来自其它订阅）；挂到所有「没有自带前置」的节点上
    nonisolated static func build(nodes: [ProxyNode],
                                  importedGroups: [[String: Any]],
                                  importedFinal: String?,
                                  overrides: [String: String],
                                  dialer: ProxyNode? = nil,
                                  extras: [ExtraSubscription] = [],
                                  currentSubscriptionID: UUID? = nil,
                                  healthCheckURL: String = SettingsStore.defaultLatencyTestURL) -> Result {
        var (nodeOuts, nameToTag) = nodeOutbounds(nodes)
        let nodeTags = nodeOuts.compactMap { $0["tag"] as? String }
        var protoByTag: [String: String] = [:]
        for o in nodeOuts {
            if let t = o["tag"] as? String, let p = (o["type"] as? String)?.lowercased() { protoByTag[t] = p }
        }
        guard !nodeTags.isEmpty else {
            return Result(outbounds: [], master: "direct", groupOutbounds: [], protoByTag: [:], hasNodes: false)
        }
        // 链式：先把订阅里的前置名映射成 tag，再挂用户前置，最后才建组（relay 复制节点出站时要拿到已映射的 detour）。
        let importedGroupNames = Set(importedGroups.compactMap { $0["tag"] as? String })
        mapDetours(&nodeOuts, nameToTag: nameToTag, groupNames: importedGroupNames)
        var dialerOuts: [[String: Any]] = []
        var dialerTag: String?
        if let dialer {
            (dialerOuts, dialerTag) = applyDialer(dialer, to: &nodeOuts, usedTags: Set(nodeTags).union(importedGroupNames))
        }

        var groupOuts: [[String: Any]]
        var relayOuts: [[String: Any]] = []
        var master: String
        if !importedGroups.isEmpty {
            var nodeByTag: [String: [String: Any]] = [:]
            for o in nodeOuts { if let t = o["tag"] as? String { nodeByTag[t] = o } }
            (groupOuts, relayOuts) = groupAndRelayOutbounds(importedGroups, allNodeTags: nodeTags, nameToTag: nameToTag,
                                                            nodeOutboundsByTag: nodeByTag,
                                                            overrides: overrides, healthCheckURL: healthCheckURL)
            if groupOuts.isEmpty {
                groupOuts = synthesizedGroups(nodeTags: nodeTags, overrides: overrides, healthCheckURL: healthCheckURL)
                master = masterTag
            } else {
                // master 必须指向实际存在的组：优先用 importedFinal（若存在），否则用第一个实际输出的组。
                // relay 链也算（MATCH 可直接指向 relay 组）。
                let actualGroupTags = Set((groupOuts + relayOuts).compactMap { $0["tag"] as? String })
                master = importedFinal.flatMap { actualGroupTags.contains($0) ? $0 : nil }
                    ?? groupOuts.first?["tag"] as? String
                    ?? masterTag
            }
        } else {
            groupOuts = synthesizedGroups(nodeTags: nodeTags, overrides: overrides, healthCheckURL: healthCheckURL)
            master = masterTag
        }
        // relay 链的末跳是真实节点出站：给 relay 组名标上末跳协议，供 UI 成员显示。
        for o in relayOuts {
            if let t = o["tag"] as? String, let p = (o["type"] as? String)?.lowercased() { protoByTag[t] = p }
        }
        // 多订阅分流：其它订阅各成一组，追加在本订阅分组之后（分组页一并展示、可切节点）。
        var usedTags = Set((nodeOuts + dialerOuts + relayOuts + groupOuts).compactMap { $0["tag"] as? String })
        var subscriptionTags: [UUID: String] = [:]
        if let currentSubscriptionID { subscriptionTags[currentSubscriptionID] = master }
        var extraNodeOuts: [[String: Any]] = []
        var extraGroupTags: Set<String> = []
        for ex in extras where ex.id != currentSubscriptionID {
            let built = extraSubscriptionOutbounds(ex, usedTags: &usedTags, overrides: overrides,
                                                   healthCheckURL: healthCheckURL)
            guard let tag = built.selectorTag else { continue }
            subscriptionTags[ex.id] = tag
            extraNodeOuts += built.nodes
            groupOuts += built.groups
            extraGroupTags.formUnion(built.groups.compactMap { $0["tag"] as? String })
            for o in built.nodes {
                if let t = o["tag"] as? String, let p = (o["type"] as? String)?.lowercased() { protoByTag[t] = p }
            }
        }

        var chainOuts = nodeOuts + dialerOuts + relayOuts + extraNodeOuts
        sanitizeDetours(&chainOuts, groups: groupOuts)
        // 订阅自带前置被断开（目标没了 / 成环）的节点，补挂用户前置；再校验一遍（前置在本订阅内时仍可能成环）。
        if let dialerTag {
            let nodeTagSet = Set(nodeTags)
            var patched = false
            for i in chainOuts.indices {
                guard let t = chainOuts[i]["tag"] as? String, nodeTagSet.contains(t), t != dialerTag,
                      chainOuts[i]["detour"] == nil else { continue }
                chainOuts[i]["detour"] = dialerTag
                patched = true
            }
            if patched { sanitizeDetours(&chainOuts, groups: groupOuts) }
        }
        return Result(outbounds: chainOuts + groupOuts, master: master,
                      groupOutbounds: groupOuts, protoByTag: protoByTag, hasNodes: true,
                      subscriptionTags: subscriptionTags, extraGroupTags: extraGroupTags)
    }

    /// 其它订阅 → 节点出站（tag 加订阅名前缀，免与本订阅重名）+ selector/urltest 两组。无节点 → selectorTag nil。
    /// 节点自带 dialer-proxy 只在该订阅内按节点名映射（不导入它的分组，指向组的前置丢弃）。
    nonisolated static func extraSubscriptionOutbounds(_ ex: ExtraSubscription, usedTags: inout Set<String>,
                                                       overrides: [String: String],
                                                       healthCheckURL: String)
        -> (nodes: [[String: Any]], groups: [[String: Any]], selectorTag: String?) {
        var (outs, nameToTag) = nodeOutbounds(ex.nodes)
        guard !outs.isEmpty else { return ([], [], nil) }
        func unique(_ base: String) -> String {
            var t = base, n = 2
            while usedTags.contains(t) { t = "\(base) \(n)"; n += 1 }
            usedTags.insert(t)
            return t
        }
        let base = ex.name.trimmingCharacters(in: .whitespaces).isEmpty ? String(localized: "订阅") : ex.name
        let selTag = unique(base)
        let autoGroupTag = unique(String(localized: "\(base) · 自动"))
        mapDetours(&outs, nameToTag: nameToTag, groupNames: [])
        var rename: [String: String] = [:]
        for i in outs.indices {
            guard let old = outs[i]["tag"] as? String else { continue }
            let new = unique("\(base) · \(old)")
            rename[old] = new
            outs[i]["tag"] = new
        }
        for i in outs.indices {
            if let d = outs[i]["detour"] as? String { outs[i]["detour"] = rename[d] }
        }
        let members = outs.compactMap { $0["tag"] as? String }
        let auto: [String: Any] = [
            "type": "urltest", "tag": autoGroupTag, "outbounds": members,
            "url": healthCheckURL, "interval": "300s", "idle_timeout": "2100s",
        ]
        let selMembers = [autoGroupTag] + members
        let sel: [String: Any] = [
            "type": "selector", "tag": selTag, "outbounds": selMembers,
            "default": overrides[selTag].flatMap { selMembers.contains($0) ? $0 : nil } ?? autoGroupTag,
        ]
        return (outs, [sel, auto], selTag)
    }

    // MARK: 链式代理（detour）

    /// 前置出站的 tag 前缀（前置节点来自其它订阅时，以独立出站加入，免与本订阅节点重名）。
    nonisolated static let dialerTagPrefix = String(localized: "前置 · ")

    /// 把节点出站里的 `detour`（订阅里的前置名：Clash `dialer-proxy` / sing-box `detour`）映射成实际 tag：
    /// 节点名 → 唯一化后的节点 tag；组名原样（组 tag 即组名）。找不到 → 去掉，退化为直接拨号。
    /// （组之后可能被跳过，最终是否存在由 `sanitizeDetours` 兜底。）
    nonisolated static func mapDetours(_ nodeOuts: inout [[String: Any]], nameToTag: [String: String],
                                       groupNames: Set<String>) {
        for i in nodeOuts.indices {
            guard let raw = nodeOuts[i]["detour"] as? String else { continue }
            let target = nameToTag[raw] ?? (groupNames.contains(raw) ? raw : nil)
            nodeOuts[i]["detour"] = (target == nodeOuts[i]["tag"] as? String) ? nil : target
        }
    }

    /// 挂用户前置：所有没有自带前置的节点 detour → 前置。前置就在本订阅里（同一节点）→ 直接引用它的 tag，
    /// 它自己不挂；否则以独立出站加入（去掉它自己的 detour——其前置链属于另一个订阅，这里无从解析）。
    /// 返回需要额外加入的出站 + 前置 tag。
    nonisolated static func applyDialer(_ dialer: ProxyNode, to nodeOuts: inout [[String: Any]],
                                        usedTags: Set<String>) -> (extra: [[String: Any]], tag: String?) {
        guard let data = dialer.outboundJSON.data(using: .utf8),
              var dob = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return ([], nil) }
        var extra: [[String: Any]] = []
        let dialerTag: String
        if let idx = nodeOuts.firstIndex(where: { sameOutbound($0, dob) }), let t = nodeOuts[idx]["tag"] as? String {
            dialerTag = t
        } else {
            var tag = dialerTagPrefix + dialer.label, n = 2
            while usedTags.contains(tag) { tag = "\(dialerTagPrefix)\(dialer.label) \(n)"; n += 1 }
            dob["tag"] = tag
            dob["detour"] = nil
            extra.append(dob)
            dialerTag = tag
        }
        for i in nodeOuts.indices where nodeOuts[i]["detour"] == nil && nodeOuts[i]["tag"] as? String != dialerTag {
            nodeOuts[i]["detour"] = dialerTag
        }
        return (extra, dialerTag)
    }

    /// 同一节点判定：除 tag 外的出站配置完全一致（tag 会被唯一化，不可比）。
    nonisolated private static func sameOutbound(_ a: [String: Any], _ b: [String: Any]) -> Bool {
        var a = a, b = b
        a["tag"] = nil; b["tag"] = nil; a["detour"] = nil; b["detour"] = nil
        return NSDictionary(dictionary: a).isEqual(to: b)
    }

    /// 最终校验：detour 指向的出站必须存在；且不得成环（前置组里又含自己——sing-box 会直接
    /// `FATAL circular outbound dependency` 起不来）。不满足就断开该 detour，退化为直接拨号。
    nonisolated static func sanitizeDetours(_ outs: inout [[String: Any]], groups: [[String: Any]]) {
        let allTags = Set((outs + groups).compactMap { $0["tag"] as? String } + [SpecialOutbound.direct])
        for i in outs.indices {
            if let d = outs[i]["detour"] as? String, !allTags.contains(d) || d == SpecialOutbound.direct {
                outs[i]["detour"] = nil
            }
        }
        // 边 = detour + 组成员。逐个检查「从前置出发能否回到自己」，能则断开该 detour。
        var edges: [String: [String]] = [:]
        for o in groups + outs {
            guard let t = o["tag"] as? String else { continue }
            var e = (o["outbounds"] as? [String]) ?? []
            if let d = o["detour"] as? String { e.append(d) }
            edges[t] = e
        }
        func reaches(_ from: String, _ target: String) -> Bool {
            var stack = [from], seen = Set<String>()
            while let cur = stack.popLast() {
                if cur == target { return true }
                guard seen.insert(cur).inserted else { continue }
                stack += edges[cur] ?? []
            }
            return false
        }
        for i in outs.indices {
            guard let tag = outs[i]["tag"] as? String, let d = outs[i]["detour"] as? String else { continue }
            if reaches(d, tag) {
                outs[i]["detour"] = nil
                edges[tag] = edges[tag]?.filter { $0 != d }
            }
        }
    }

    /// Clash relay 组 → sing-box detour 链（sing-box 没有 relay 类型）。
    /// relay `[A, B, C]` = 本机 → A → B → C → 目标：A 原样引用（可为节点或组），B、C 各复制一份节点出站，
    /// B 副本 detour=A、C 副本 detour=B，末跳副本的 tag 就用 relay 组名，规则/父组照常按组名指向它。
    /// 第 2 跳起必须是节点（组上没法挂 detour）；不满足 → nil（该 relay 组被跳过）。
    nonisolated static func relayChain(tag: String, hops rawHops: [String],
                                       nodeOutboundsByTag: [String: [String: Any]],
                                       usedTags: Set<String>) -> (head: String, outbounds: [[String: Any]])? {
        let hops = rawHops.filter { $0 != SpecialOutbound.direct }
        guard let head = hops.first else { return nil }
        if hops.count == 1 {
            guard var ob = nodeOutboundsByTag[head] else { return nil }
            ob["tag"] = tag
            return (head, [ob])
        }
        var outs: [[String: Any]] = []
        var used = usedTags
        var prev = head
        for i in 1..<hops.count {
            guard var ob = nodeOutboundsByTag[hops[i]] else { return nil }
            var hopTag = tag
            if i < hops.count - 1 {
                let base = "\(tag) [\(i)]"
                hopTag = base
                var n = 2
                while used.contains(hopTag) { hopTag = "\(base) \(n)"; n += 1 }
            }
            used.insert(hopTag)
            ob["tag"] = hopTag
            ob["detour"] = prev
            outs.append(ob)
            prev = hopTag
        }
        return (head, outs)
    }

    /// 给独立测速实例用：节点转出站（tag = `n{i}`），并把 detour 指向的前置**节点**一并补进来（tag = `d{k}`，
    /// 递归支持多级前置），使测出的是整条链的延迟。前置是组（测速实例里没有组）或找不到 → 去掉 detour，只测本跳。
    /// dialer（用户前置，tag `dx`）与运行配置一致：挂到所有没有自带前置的节点（含补进来的前置节点）上。
    nonisolated static func standaloneOutbounds(_ nodes: [ProxyNode], pool: [ProxyNode],
                                                dialer: ProxyNode? = nil) -> [[String: Any]] {
        func decode(_ n: ProxyNode) -> [String: Any]? {
            guard let data = n.outboundJSON.data(using: .utf8) else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
        var byName: [String: ProxyNode] = [:]
        for n in pool + nodes where byName.index(forKey: n.label) == nil { byName[n.label] = n }
        var deps: [[String: Any]] = []
        var depTag: [String: String] = [:]   // 前置节点名 → d{k}
        var visiting = Set<String>()
        func resolve(_ name: String) -> String? {
            if let t = depTag[name] { return t }
            guard !visiting.contains(name), visiting.count < 8,
                  let node = byName[name], var ob = decode(node) else { return nil }
            visiting.insert(name); defer { visiting.remove(name) }
            ob["detour"] = (ob["detour"] as? String).flatMap(resolve)
            let t = "d\(deps.count)"
            ob["tag"] = t
            depTag[name] = t
            deps.append(ob)
            return t
        }
        var outs: [[String: Any]] = []
        for (i, node) in nodes.enumerated() {
            guard var ob = decode(node) else { continue }
            ob["tag"] = "n\(i)"
            if let d = ob["detour"] as? String {
                visiting = [node.label]
                ob["detour"] = resolve(d)
            }
            outs.append(ob)
        }
        guard let dialer, var dob = decode(dialer) else { return outs + deps }
        dob["tag"] = "dx"
        dob["detour"] = nil
        var all = outs + deps
        for i in all.indices where all[i]["detour"] == nil && !sameOutbound(all[i], dob) {
            all[i]["detour"] = "dx"
        }
        return all + [dob]
    }

    /// 合成默认组（机场没给 proxy-groups 时）：
    /// `Auto`(urltest, 全部节点) + `Proxy`(selector, [Auto] + 全部节点, default = override ?? Auto)。
    /// 用户在 `Proxy` 里点 `Auto` = 按延迟自动；点某节点 = 钉住该节点。
    nonisolated static func synthesizedGroups(nodeTags: [String], overrides: [String: String],
                                              healthCheckURL: String = SettingsStore.defaultLatencyTestURL) -> [[String: Any]] {
        let auto: [String: Any] = [
            "type": "urltest", "tag": autoTag, "outbounds": nodeTags,
            "url": healthCheckURL, "interval": "300s", "idle_timeout": "2100s",   // interval ≤ idle_timeout
        ]
        let proxyMembers = [autoTag] + nodeTags
        let sel = overrides[masterTag].flatMap { proxyMembers.contains($0) ? $0 : nil }
        let proxy: [String: Any] = [
            "type": "selector", "tag": masterTag, "outbounds": proxyMembers,
            "default": sel ?? autoTag,
        ]
        return [auto, proxy]
    }

    // MARK: 节点 → 出站

    /// 把订阅节点转成 sing-box 出站（tag 唯一化）；返回出站数组 + 「原始节点名 → 唯一 tag」映射（组按名引用）。
    nonisolated static func nodeOutbounds(_ nodes: [ProxyNode]) -> (outbounds: [[String: Any]], nameToTag: [String: String]) {
        var outs: [[String: Any]] = []
        var nameToTag: [String: String] = [:]
        var used = Set<String>()
        for node in nodes {
            guard let data = node.outboundJSON.data(using: .utf8),
                  var ob = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let base = node.label.isEmpty ? "node" : node.label
            var tag = base, i = 2
            while used.contains(tag) { tag = "\(base) \(i)"; i += 1 }
            used.insert(tag)
            ob["tag"] = tag
            outs.append(ob)
            if nameToTag[node.label] == nil { nameToTag[node.label] = tag }
        }
        return (outs, nameToTag)
    }

    /// 重建「成员 tag → 节点」映射，与 `nodeOutbounds` 的取 tag / 去重逻辑完全一致，
    /// 保证离线成员名能对回正确的节点（整组测速冷路径用）。
    nonisolated static func tagToNodeMap(_ nodes: [ProxyNode]) -> [String: ProxyNode] {
        var map: [String: ProxyNode] = [:]
        var used = Set<String>()
        for node in nodes {
            guard let data = node.outboundJSON.data(using: .utf8),
                  (try? JSONSerialization.jsonObject(with: data)) != nil else { continue }
            let base = node.label.isEmpty ? "node" : node.label
            var tag = base, i = 2
            while used.contains(tag) { tag = "\(base) \(i)"; i += 1 }
            used.insert(tag)
            map[tag] = node
        }
        return map
    }

    nonisolated private static func orderedUnique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }

    // MARK: proxy-group → 出站

    /// 把订阅 proxy-group 定义转成 sing-box selector / url-test 出站。成员名解析为节点 tag / 嵌套组 / direct；
    /// useAll 展开为全部节点；空组兜底为全部节点（或 direct）。
    /// url-test **永远只读自动**（sing-box / clash_api 不支持手动切 url-test）；要钉节点请切其父 selector。
    nonisolated static func groupOutbounds(_ groups: [[String: Any]], allNodeTags: [String], nameToTag: [String: String],
                                           overrides: [String: String] = [:],
                                           healthCheckURL: String = SettingsStore.defaultLatencyTestURL) -> [[String: Any]] {
        groupAndRelayOutbounds(groups, allNodeTags: allNodeTags, nameToTag: nameToTag,
                               overrides: overrides, healthCheckURL: healthCheckURL).groups
    }

    /// 同 `groupOutbounds`，另返回 relay 组展开的 detour 链出站（不是分组，不进分组 UI；见 `relayChain`）。
    nonisolated static func groupAndRelayOutbounds(_ groups: [[String: Any]], allNodeTags: [String], nameToTag: [String: String],
                                                   nodeOutboundsByTag: [String: [String: Any]] = [:],
                                                   overrides: [String: String] = [:],
                                                   healthCheckURL: String = SettingsStore.defaultLatencyTestURL)
        -> (groups: [[String: Any]], relays: [[String: Any]]) {
        let groupTags = Set(groups.compactMap { $0["tag"] as? String })
        var outs: [[String: Any]] = []
        var skippedGroups: Set<String> = []  // 记录被跳过的组
        var relays: [String: (head: String, outbounds: [[String: Any]])] = [:]
        var relayOrder: [String] = []
        let usedTags = Set(allNodeTags).union(groupTags)

        // 第一遍：构建所有组，记录被跳过的
        for g in groups {
            guard let tag = g["tag"] as? String, let type = g["type"] as? String else { continue }
            var members: [String] = []
            let declaredMembers = (g["members"] as? [String]) ?? []
            let hasFilter = g["filter"] != nil || g["excludeFilter"] != nil
            let shouldExpandNodePool = (g["useAll"] as? Bool) == true || (hasFilter && declaredMembers.isEmpty)
            if shouldExpandNodePool {
                // filter / exclude-filter（正则按节点名 = tag 筛选 use 展开的节点池）。
                var pool = allNodeTags
                if let f = g["filter"] as? String {
                    guard let re = cachedRegex(f) else {
                        skippedGroups.insert(tag)
                        continue
                    }
                    pool = pool.filter { re.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }
                }
                if let ex = g["excludeFilter"] as? String {
                    guard let re = cachedRegex(ex) else {
                        skippedGroups.insert(tag)
                        continue
                    }
                    pool = pool.filter { re.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) == nil }
                }
                members += pool
            }
            for name in declaredMembers {
                if name.uppercased() == "DIRECT" { members.append(SpecialOutbound.direct) }
                else if SpecialOutbound.isBlocked(name) { continue }
                else if groupTags.contains(name) { members.append(name) }      // 嵌套组
                else if let t = nameToTag[name] { members.append(t) }          // 节点名
            }
            // 去重保序
            members = orderedUnique(members)
            if type == "relay" {
                // relay 保持声明顺序（逐跳），不做空组兜底：链不成立就整组跳过，别静默退化成直连/普通选择。
                if let chain = relayChain(tag: tag, hops: declaredMembers.compactMap { name in
                       if name.uppercased() == "DIRECT" { return SpecialOutbound.direct }
                       if groupTags.contains(name) { return name }
                       return nameToTag[name]
                   }, nodeOutboundsByTag: nodeOutboundsByTag, usedTags: usedTags) {
                    relays[tag] = chain
                    relayOrder.append(tag)
                } else {
                    skippedGroups.insert(tag)
                }
                continue
            }
            // 空组兜底：有过滤器且筛选为空时跳过该组（避免静默回退直连），
            // 否则兜底为全部节点（无节点时才用 direct）。
            if members.isEmpty {
                if hasFilter && shouldExpandNodePool {
                    skippedGroups.insert(tag)
                    continue
                }
                members = allNodeTags.isEmpty ? ["direct"] : allNodeTags
            }
            var o: [String: Any] = ["type": type, "tag": tag, "outbounds": members]
            if type == "urltest" {
                o["url"] = healthCheckURL
                // 健康检查间隔限幅到 [60, 600]s：机场常把 interval 设得离谱（见过 36000s=10h），
                // 导致 url-test 几乎不重测、延迟一直显示「-」；过小又频繁耗流。统一收进合理区间。
                // sing-box 要求 interval ≤ idle_timeout，故 idle_timeout 按 interval+1800s 推算。
                let raw = (g["interval"] as? String).flatMap { Int($0.dropLast()) } ?? 300   // "Ns" → N
                let n = min(max(raw, 60), 600)
                o["interval"] = "\(n)s"
                o["idle_timeout"] = "\(n + 1800)s"
                if let tol = g["tolerance"] as? Int { o["tolerance"] = tol }
            } else {
                // selector：default 取用户手动选择（须在成员内），否则首个。
                o["type"] = "selector"
                let override = overrides[tag].flatMap { members.contains($0) ? $0 : nil }
                o["default"] = override ?? members.first
            }
            outs.append(o)
        }

        // 清理所有组对被跳过组的引用；父组被清空时也跳过，继续向上传播。
        var changed = true
        var iterations = 0
        let maxIterations = outs.count + 10  // 最多迭代次数 = 初始组数 + 安全边界
        while changed && iterations < maxIterations {
            iterations += 1
            changed = false
            // relay 首跳若是被跳过的组，整条链失效。
            for (tag, chain) in relays where skippedGroups.contains(chain.head) {
                relays[tag] = nil
                skippedGroups.insert(tag)
                changed = true
            }
            for i in outs.indices.reversed() {
                guard let tag = outs[i]["tag"] as? String,
                      var members = outs[i]["outbounds"] as? [String] else { continue }
                members.removeAll { skippedGroups.contains($0) }
                if members.isEmpty {
                    skippedGroups.insert(tag)
                    outs.remove(at: i)
                    changed = true
                    continue
                }
                outs[i]["outbounds"] = members
                if outs[i]["type"] as? String == "selector",
                   let def = outs[i]["default"] as? String,
                   !members.contains(def) {
                    outs[i]["default"] = members.first
                }
            }
        }

        // 如果达到最大迭代次数，可能存在循环依赖（理论上不应发生）
        // 此处静默处理，避免阻塞订阅刷新
        if iterations >= maxIterations {
            // 循环依赖检测：已达到最大迭代次数，可能订阅中存在循环引用
            // 保留当前状态继续处理，避免完全失败
        }

        let relayOuts = relayOrder.compactMap { relays[$0] }.flatMap(\.outbounds)
        return (outs, relayOuts)
    }
}
