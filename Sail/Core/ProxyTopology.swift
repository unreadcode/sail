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

    /// 内核不接受的节点的占位：保留 tag、拦下一切连接。**不能直接删掉节点**——以它为前置的节点、relay 链会因此少一跳，
    /// 只剩它和 DIRECT 的组会改走直连，都是悄悄暴露真实 IP；占位则让这些流量明确失败。
    nonisolated static func placeholder(tag: String) -> [String: Any] { ["type": "block", "tag": tag] }
    nonisolated static func isPlaceholder(_ o: [String: Any]) -> Bool { o["type"] as? String == "block" }
    /// block 出站不认 detour 字段；链式各步骤会统一挂 detour，最后在这里去掉。
    nonisolated private static func clearPlaceholderDetours(_ outs: inout [[String: Any]]) {
        for i in outs.indices where isPlaceholder(outs[i]) { outs[i]["detour"] = nil }
    }
    /// url-test 的候选：去掉占位。去掉后没有可靠的代理了 → 只留占位，让该组明确失败；
    /// 留着 direct 的话，测速后占位必败、direct 必胜，流量会自动改走直连。
    nonisolated private static func urlTestMembers(_ members: [String], blocked: Set<String>,
                                                   isProxy: (String) -> Bool = { $0 != SpecialOutbound.direct }) -> [String] {
        let usable = members.filter { !blocked.contains($0) }
        guard usable.count < members.count else { return members }
        return usable.contains(where: isProxy) ? usable : members.filter(blocked.contains)
    }
    /// selector 的默认项：用户选择优先（须在成员内），否则首个；首个是占位时改用下一个可靠的代理，没有就保持占位（明确失败）。
    nonisolated private static func defaultMember(_ members: [String], override: String?, blocked: Set<String>,
                                                  isProxy: (String) -> Bool) -> String? {
        if let override, members.contains(override) { return override }
        guard let first = members.first, blocked.contains(first) else { return members.first }
        return members.first { !blocked.contains($0) && isProxy($0) } ?? first
    }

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

    /// 拒绝可能灾难性回溯的模式：反向引用，以及「内含无界量词的组再被无界重复」如 `(a+)+`、`((a+)?)*`。
    /// `(\d+)?` 只出现至多一次，是地区筛选模板里的常见写法，不算。
    nonisolated private static func isRegexSafe(_ pattern: String) -> Bool {
        guard pattern.count <= 1024 else { return false }
        let p = Array(pattern)
        /// i 处的量词是否无界（`*` `+` `{n,}`）；`{n}` / `{n,m}` 作用在组上时也按无界算（outer）。
        func unbounded(_ i: Int, outer: Bool = false) -> Bool {
            guard i < p.count else { return false }
            if p[i] == "*" || p[i] == "+" { return true }
            guard p[i] == "{", let end = p[i...].firstIndex(of: "}") else { return false }
            return outer || p[end - 1] == ","
        }
        var stack = [false]   // 每层括号内是否已有无界量词
        var i = 0
        while i < p.count {
            switch p[i] {
            case "\\":
                if i + 1 < p.count, let d = p[i + 1].wholeNumberValue, d > 0 { return false }
                i += 1
            case "[":   // 字符类里的符号都是字面量
                i += 1
                while i < p.count, p[i] != "]" { i += p[i] == "\\" ? 2 : 1 }
            case "(": stack.append(false)
            case ")":
                guard stack.count > 1 else { return false }
                let inner = stack.removeLast(), repeated = unbounded(i + 1, outer: true)
                if inner, repeated { return false }
                if inner || repeated { stack[stack.count - 1] = true }
            default:
                if unbounded(i) { stack[stack.count - 1] = true }
            }
            i += 1
        }
        return true
    }

    /// 节点名是否命中。名字封顶 256 字符，限制最坏情况的匹配时间。
    nonisolated private static func matches(_ re: NSRegularExpression, _ name: String) -> Bool {
        let text = String(name.prefix(256))
        return re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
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

        // 与 mihomo 一致区分大小写（否则 `US` 会选中 Russia、Australia）；要忽略大小写的模式自己带 (?i)
        guard let re = try? NSRegularExpression(pattern: pattern) else {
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

    enum FilterIssue { case unsupported, noMatch }

    struct Result {
        /// 节点出站 + 组出站（不含 direct，调用方自行追加）。
        var outbounds: [[String: Any]]
        /// 主选择器 tag：route.final / 「走代理」去向。无节点时为 "direct"。
        var master: String
        /// 仅组出站（供离线 UI 解析成 Group）。
        var groupOutbounds: [[String: Any]]
        /// 节点 tag → 协议类型（离线给成员标协议用）。
        var protoByTag: [String: String]
        /// 成员 tag → 本订阅节点（离线整组测速用）。
        var nodeByTag: [String: ProxyNode] = [:]
        /// 因筛选条件没建成的机场分组 → 原因（给日志用）。
        var filterIssues: [String: FilterIssue] = [:]
        /// 是否有节点（hasProxy）。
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
        var dialer: ProxyNode? = nil   // 该订阅自己的前置代理
    }

    /// 构建出站拓扑。
    /// - nodes: 选中订阅的节点
    /// - importedGroups: route.json 里的 groups（机场自带，已转换）；空 → 合成默认组
    /// - importedFinal: route.json 的 final（机场 MATCH 去向，= 主选择器组）
    /// - overrides: 各组的手动选择（groupName → memberTag），作 selector 的 default
    /// - dialer: 用户设的前置节点（可来自其它订阅）；挂到所有「没有自带前置」的节点上
    /// - rejected: 内核不接受的节点（outboundJSON），以占位出站代替（见 KernelRunner.rejectedNodes）
    nonisolated static func build(nodes: [ProxyNode],
                                  importedGroups: [[String: Any]],
                                  importedFinal: String?,
                                  overrides: [String: String],
                                  dialer: ProxyNode? = nil,
                                  extras: [ExtraSubscription] = [],
                                  currentSubscriptionID: UUID? = nil,
                                  rejected: Set<String> = [],
                                  healthCheckURL: String = SettingsStore.defaultLatencyTestURL) -> Result {
        // tag 重复会让内核起不来。组彼此重名或叫 `direct` → 只留可用的第一个；节点与组重名 → 节点加序号让位
        // （成员引用本就是组名优先）。Proxy / Auto 只在要合成默认组时才占用，机场分组下叫这名字的节点保持原 tag。
        var reserved: Set<String> = [SpecialOutbound.direct, SpecialOutbound.reject]
        let importedGroups = importedGroups.filter { g in
            (g["tag"] as? String).map { reserved.insert($0).inserted } ?? false
        }
        if importedGroups.isEmpty { reserved.formUnion([masterTag, autoTag]) }
        let taggedNodes = tagged(nodes, reserved: reserved)
        var (nodeOuts, nameToTag) = nodeOutbounds(taggedNodes, rejected: rejected)
        let nodeTags = nodeOuts.compactMap { $0["tag"] as? String }
        let blocked = Set(nodeOuts.filter(isPlaceholder).compactMap { $0["tag"] as? String })
        var protoByTag: [String: String] = [:]
        for n in taggedNodes { if let p = n.outbound["type"] as? String { protoByTag[n.tag] = p.lowercased() } }
        guard !nodeTags.isEmpty else {
            return Result(outbounds: [], master: "direct", groupOutbounds: [], protoByTag: [:], hasNodes: false)
        }
        // 链式：先把订阅里的前置名映射成 tag，再挂用户前置，最后才建组（relay 复制节点出站时要拿到已映射的 detour）。
        let importedGroupNames = Set(importedGroups.compactMap { $0["tag"] as? String })
        mapDetours(&nodeOuts, nameToTag: nameToTag, groupNames: importedGroupNames)
        var dialerOuts: [[String: Any]] = []
        var dialerByNode: [String: String] = [:]   // 节点 tag → 用户前置 tag
        if let dialer {
            let applied = applyDialer(dialer, to: &nodeOuts, usedTags: Set(nodeTags).union(importedGroupNames), rejected: rejected)
            dialerOuts = applied.extra
            if let t = applied.tag { for n in nodeTags where n != t { dialerByNode[n] = t } }
        }

        var groupOuts: [[String: Any]]
        var relayOuts: [[String: Any]] = []
        var filterIssues: [String: FilterIssue] = [:]
        var masters: [String] = []
        var master: String
        if !importedGroups.isEmpty {
            var nodeByTag: [String: [String: Any]] = [:]
            for o in nodeOuts { if let t = o["tag"] as? String { nodeByTag[t] = o } }
            (groupOuts, relayOuts, filterIssues, masters) = groupAndRelayOutbounds(importedGroups, allNodeTags: nodeTags, nameToTag: nameToTag,
                                                            nodeOutboundsByTag: nodeByTag,
                                                            overrides: overrides, healthCheckURL: healthCheckURL)
            if groupOuts.isEmpty {
                // 机场组全是 relay 或都不可用：补一对默认组，名字避开节点与 relay
                let relayTags = Set(relayOuts.compactMap { $0["tag"] as? String })
                var used = relayTags.union(nodeTags).union(dialerOuts.compactMap { $0["tag"] as? String })
                let proxyName = uniqueTag(masterTag, used: &used), autoName = uniqueTag(autoTag, used: &used)
                groupOuts = synthesizedGroups(nodeTags: nodeTags, overrides: overrides, healthCheckURL: healthCheckURL,
                                              blocked: blocked, master: proxyName, auto: autoName)
                master = importedFinal.flatMap { relayTags.contains($0) ? $0 : nil } ?? proxyName
            } else {
                // master 必须指向实际存在的组：优先用 importedFinal（若存在），relay 链也算（MATCH 可直接指向 relay 组）。
                // 否则（MATCH 是 DIRECT 等）用第一个能走到节点的组：拦截组、直连组排在前面时不能拿来当「走代理」的去向。
                let actualGroupTags = Set((groupOuts + relayOuts).compactMap { $0["tag"] as? String })
                master = importedFinal.flatMap { actualGroupTags.contains($0) ? $0 : nil }
                    ?? masters.first
                    ?? groupOuts.first?["tag"] as? String
                    ?? masterTag
            }
        } else {
            groupOuts = synthesizedGroups(nodeTags: nodeTags, overrides: overrides, healthCheckURL: healthCheckURL, blocked: blocked)
            master = masterTag
        }
        // relay 链的末跳是真实节点出站：给 relay 组名标上末跳协议，供 UI 成员显示。
        for o in relayOuts {
            if let t = o["tag"] as? String, let p = (o["type"] as? String)?.lowercased() { protoByTag[t] = p }
        }
        // 多订阅分流：其它订阅各成一组，追加在本订阅分组之后（分组页一并展示、可切节点）。
        var usedTags = reserved.union((nodeOuts + dialerOuts + relayOuts + groupOuts).compactMap { $0["tag"] as? String })
        var subscriptionTags: [UUID: String] = [:]
        if let currentSubscriptionID { subscriptionTags[currentSubscriptionID] = master }
        var extraNodeOuts: [[String: Any]] = []
        var extraGroupTags: Set<String> = []
        for ex in extras where ex.id != currentSubscriptionID {
            let built = extraSubscriptionOutbounds(ex, usedTags: &usedTags, overrides: overrides, rejected: rejected,
                                                   healthCheckURL: healthCheckURL)
            guard let tag = built.selectorTag else { continue }
            subscriptionTags[ex.id] = tag
            extraNodeOuts += built.nodes + built.dialerOuts
            dialerByNode.merge(built.dialerByNode) { a, _ in a }
            groupOuts += built.groups
            extraGroupTags.formUnion(built.groups.compactMap { $0["tag"] as? String })
            for o in built.nodes {
                if let t = o["tag"] as? String, let p = (o["type"] as? String)?.lowercased() { protoByTag[t] = p }
            }
        }

        var chainOuts = nodeOuts + dialerOuts + relayOuts + extraNodeOuts
        clearPlaceholderDetours(&chainOuts)
        sanitizeDetours(&chainOuts, groups: groupOuts)
        // 订阅自带前置被断开（目标没了 / 成环）的节点，补挂用户前置；再校验一遍（前置在本订阅内时仍可能成环）。
        var patched = false
        for i in chainOuts.indices {
            guard let t = chainOuts[i]["tag"] as? String, let front = dialerByNode[t],
                  chainOuts[i]["detour"] == nil, !isPlaceholder(chainOuts[i]) else { continue }
            chainOuts[i]["detour"] = front
            patched = true
        }
        if patched { sanitizeDetours(&chainOuts, groups: groupOuts) }
        // REJECT 成员对应的拦截出站，有组用到才加
        let rejectOuts = groupOuts.contains { ($0["outbounds"] as? [String] ?? []).contains(SpecialOutbound.reject) }
            ? [placeholder(tag: SpecialOutbound.reject)] : []
        return Result(outbounds: chainOuts + rejectOuts + groupOuts, master: master,
                      groupOutbounds: groupOuts, protoByTag: protoByTag,
                      nodeByTag: Dictionary(uniqueKeysWithValues: taggedNodes.map { ($0.tag, $0.node) }),
                      filterIssues: filterIssues, hasNodes: true,
                      subscriptionTags: subscriptionTags, extraGroupTags: extraGroupTags)
    }

    /// 其它订阅 → 节点出站（tag 加订阅名前缀，免与本订阅重名）+ selector/urltest 两组。无节点 → selectorTag nil。
    /// 节点自带 dialer-proxy 只在该订阅内按节点名映射（不导入它的分组，指向组的前置丢弃）。
    nonisolated static func extraSubscriptionOutbounds(_ ex: ExtraSubscription, usedTags: inout Set<String>,
                                                       overrides: [String: String],
                                                       rejected: Set<String> = [],
                                                       healthCheckURL: String)
        -> (nodes: [[String: Any]], groups: [[String: Any]], selectorTag: String?,
            dialerOuts: [[String: Any]], dialerByNode: [String: String]) {
        var (outs, nameToTag) = nodeOutbounds(tagged(ex.nodes, reserved: []), rejected: rejected)
        guard !outs.isEmpty else { return ([], [], nil, [], [:]) }
        let base = ex.name.trimmingCharacters(in: .whitespaces).isEmpty ? String(localized: "订阅") : ex.name
        let selTag = uniqueTag(base, used: &usedTags)
        let autoGroupTag = uniqueTag(String(localized: "\(base) · 自动"), used: &usedTags)
        mapDetours(&outs, nameToTag: nameToTag, groupNames: [])
        var rename: [String: String] = [:]
        for i in outs.indices {
            guard let old = outs[i]["tag"] as? String else { continue }
            let new = uniqueTag("\(base) · \(old)", used: &usedTags)
            rename[old] = new
            outs[i]["tag"] = new
        }
        for i in outs.indices {
            if let d = outs[i]["detour"] as? String { outs[i]["detour"] = rename[d] }
        }
        let members = outs.compactMap { $0["tag"] as? String }
        let blocked = Set(outs.filter(isPlaceholder).compactMap { $0["tag"] as? String })
        let auto: [String: Any] = [
            "type": "urltest", "tag": autoGroupTag, "outbounds": urlTestMembers(members, blocked: blocked),
            "url": healthCheckURL, "interval": "300s", "idle_timeout": "2100s",
        ]
        let selMembers = [autoGroupTag] + members
        let sel: [String: Any] = [
            "type": "selector", "tag": selTag, "outbounds": selMembers,
            "default": overrides[selTag].flatMap { selMembers.contains($0) ? $0 : nil } ?? autoGroupTag,
        ]
        // 前置不进成员列表：它可能是别的订阅的节点
        var dialerOuts: [[String: Any]] = [], dialerByNode: [String: String] = [:]
        if let dialer = ex.dialer {
            let applied = applyDialer(dialer, to: &outs, usedTags: usedTags, rejected: rejected)
            dialerOuts = applied.extra
            usedTags.formUnion(applied.extra.compactMap { $0["tag"] as? String })
            if let t = applied.tag { for m in members where m != t { dialerByNode[m] = t } }
        }
        return (outs, [sel, auto], selTag, dialerOuts, dialerByNode)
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
                                        usedTags: Set<String>, rejected: Set<String> = []) -> (extra: [[String: Any]], tag: String?) {
        guard var dob = rejected.contains(dialer.outboundJSON) ? placeholder(tag: "") : dialer.outbound else { return ([], nil) }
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
    nonisolated static func sameOutbound(_ a: [String: Any], _ b: [String: Any]) -> Bool {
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
                                                dialer: ProxyNode? = nil,
                                                rejected: Set<String> = []) -> [[String: Any]] {
        // 内核不接受的节点换成占位：测它自己、或经过它的链都得到超时，与实际运行一致
        func decode(_ n: ProxyNode) -> [String: Any]? { rejected.contains(n.outboundJSON) ? placeholder(tag: "") : n.outbound }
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
        guard let dialer, var dob = decode(dialer) else {
            var all = outs + deps
            clearPlaceholderDetours(&all)
            return all
        }
        dob["tag"] = "dx"
        dob["detour"] = nil
        var all = outs + deps
        for i in all.indices where all[i]["detour"] == nil && !sameOutbound(all[i], dob) {
            all[i]["detour"] = "dx"
        }
        clearPlaceholderDetours(&all)
        return all + [dob]
    }

    /// 合成默认组（机场没给 proxy-groups 时）：
    /// `Auto`(urltest, 全部节点) + `Proxy`(selector, [Auto] + 全部节点, default = override ?? Auto)。
    /// 用户在 `Proxy` 里点 `Auto` = 按延迟自动；点某节点 = 钉住该节点。
    nonisolated static func synthesizedGroups(nodeTags: [String], overrides: [String: String],
                                              healthCheckURL: String = SettingsStore.defaultLatencyTestURL,
                                              blocked: Set<String> = [],
                                              master: String = masterTag, auto autoName: String = autoTag) -> [[String: Any]] {
        let auto: [String: Any] = [
            "type": "urltest", "tag": autoName, "outbounds": urlTestMembers(nodeTags, blocked: blocked),
            "url": healthCheckURL, "interval": "300s", "idle_timeout": "2100s",   // interval ≤ idle_timeout
        ]
        let proxyMembers = [autoName] + nodeTags
        let sel = overrides[master].flatMap { proxyMembers.contains($0) ? $0 : nil }
        let proxy: [String: Any] = [
            "type": "selector", "tag": master, "outbounds": proxyMembers,
            "default": sel ?? autoName,
        ]
        return [auto, proxy]
    }

    // MARK: 节点 → 出站

    /// 取一个未占用的 tag：重名时加序号，并登记为已占用。
    nonisolated private static func uniqueTag(_ base: String, used: inout Set<String>) -> String {
        var tag = base, i = 2
        while used.contains(tag) { tag = "\(base) \(i)"; i += 1 }
        used.insert(tag)
        return tag
    }

    /// 给节点逐个分配唯一 tag（避开 reserved）。
    nonisolated private static func tagged(_ nodes: [ProxyNode], reserved: Set<String>)
        -> [(tag: String, node: ProxyNode, outbound: [String: Any])] {
        var used = reserved
        return nodes.compactMap { node in
            guard var ob = node.outbound else { return nil }
            let tag = uniqueTag(node.label.isEmpty ? "node" : node.label, used: &used)
            ob["tag"] = tag
            return (tag, node, ob)
        }
    }

    /// 节点 → sing-box 出站；返回出站数组 + 「原始节点名 → 唯一 tag」映射（组按名引用）。rejected 里的换成占位。
    nonisolated private static func nodeOutbounds(_ nodes: [(tag: String, node: ProxyNode, outbound: [String: Any])],
                                                  rejected: Set<String>)
        -> (outbounds: [[String: Any]], nameToTag: [String: String]) {
        var outs: [[String: Any]] = []
        var nameToTag: [String: String] = [:]
        for (tag, node, ob) in nodes {
            outs.append(rejected.contains(node.outboundJSON) ? placeholder(tag: tag) : ob)
            if nameToTag[node.label] == nil { nameToTag[node.label] = tag }
        }
        return (outs, nameToTag)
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
        -> (groups: [[String: Any]], relays: [[String: Any]], filterIssues: [String: FilterIssue], masters: [String]) {
        let groupTags = Set(groups.compactMap { $0["tag"] as? String })
        var outs: [[String: Any]] = []
        var skippedGroups: Set<String> = []  // 记录被跳过的组
        var filterIssues: [String: FilterIssue] = [:]
        var relays: [String: (head: String, outbounds: [[String: Any]])] = [:]
        var relayOrder: [String] = []
        let usedTags = Set(allNodeTags).union(groupTags)
        let blocked = Set(nodeOutboundsByTag.filter { isPlaceholder($0.value) }.keys)
        // 替补占位时的「可靠代理」：不是 direct，也不是（含嵌套）成员里有 DIRECT 的组，如机场常见的「全球直连」
        let declared = Dictionary(groups.compactMap { g in (g["tag"] as? String).map { ($0, (g["members"] as? [String]) ?? []) } },
                                  uniquingKeysWith: { a, _ in a })
        func isProxy(_ name: String) -> Bool {
            if SpecialOutbound.isReject(name) { return false }
            var stack = [name], seen = Set<String>()
            while let cur = stack.popLast() {
                if cur.uppercased() == "DIRECT" { return false }
                if seen.insert(cur).inserted { stack += declared[cur] ?? [] }
            }
            return true
        }

        // 第一遍：构建所有组，记录被跳过的
        for g in groups {
            guard let tag = g["tag"] as? String, let type = g["type"] as? String else { continue }
            var members: [String] = []
            let declaredMembers = (g["members"] as? [String]) ?? []
            let hasFilter = g["filter"] != nil || g["excludeFilter"] != nil
            let shouldExpandNodePool = (g["useAll"] as? Bool) == true || (hasFilter && declaredMembers.isEmpty)
            // 声明的成员在前、展开的节点池在后（与 mihomo 一致）：默认成员是首个，顺序反了 `[DIRECT, …] + include-all` 会变成走节点
            for name in declaredMembers {
                if groupTags.contains(name), name != tag { members.append(name) }          // 嵌套组（与自己同名的是节点）；先于内置名判断
                else if name.uppercased() == "DIRECT" { members.append(SpecialOutbound.direct) }
                else if SpecialOutbound.isReject(name) { members.append(SpecialOutbound.reject) }
                else if SpecialOutbound.isBlocked(name) { continue }
                else if let t = nameToTag[name] { members.append(t) }          // 节点名
            }
            if shouldExpandNodePool {
                // filter / exclude-filter（正则按节点名 = tag 筛选 use 展开的节点池）。
                var pool = allNodeTags
                // 反引号分隔多个模式（mihomo 写法）：filter 按模式顺序逐个取，exclude-filter 命中任一就排除
                func patterns(_ key: String) -> [NSRegularExpression]? {
                    var out: [NSRegularExpression] = []
                    for p in ((g[key] as? String) ?? "").split(separator: "`") {
                        guard let re = cachedRegex(String(p)) else { return nil }
                        out.append(re)
                    }
                    return out
                }
                guard let include = patterns("filter"), let exclude = patterns("excludeFilter") else {
                    skippedGroups.insert(tag)
                    filterIssues[tag] = .unsupported
                    continue
                }
                if !include.isEmpty { pool = include.flatMap { re in pool.filter { matches(re, $0) } } }
                pool.removeAll { name in exclude.contains { matches($0, name) } }
                members += pool
            }
            // 去重保序
            members = orderedUnique(members)
            if type == "relay" {
                // relay 保持声明顺序（逐跳），不做空组兜底：链不成立就整组跳过，别静默退化成直连/普通选择。
                if let chain = relayChain(tag: tag, hops: declaredMembers.compactMap { name in
                       if name.uppercased() == "DIRECT" { return SpecialOutbound.direct }
                       if groupTags.contains(name), name != tag { return name }
                       return nameToTag[name]
                   }, nodeOutboundsByTag: nodeOutboundsByTag, usedTags: usedTags) {
                    relays[tag] = chain
                    relayOrder.append(tag)
                } else {
                    skippedGroups.insert(tag)
                }
                continue
            }
            // 自动测速组选不出 REJECT（永远测不通），去掉；只有 REJECT 的组保留它，照样拦截
            if type == "urltest", members != [SpecialOutbound.reject] { members.removeAll { $0 == SpecialOutbound.reject } }
            // 只写了 PASS 等 Sail 不支持的特殊去向：跳过该组，不能兜底成全部节点
            if members.isEmpty, !declaredMembers.isEmpty, declaredMembers.allSatisfy(SpecialOutbound.isBlocked) {
                skippedGroups.insert(tag)
                continue
            }
            // 空组兜底：有过滤器且筛选为空时跳过该组（避免静默回退直连），
            // 否则兜底为全部节点（无节点时才用 direct）。
            if members.isEmpty {
                if hasFilter && shouldExpandNodePool {
                    skippedGroups.insert(tag)
                    filterIssues[tag] = .noMatch
                    continue
                }
                members = allNodeTags.isEmpty ? ["direct"] : allNodeTags
            }
            if type == "urltest" { members = urlTestMembers(members, blocked: blocked, isProxy: isProxy) }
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
                o["default"] = defaultMember(members, override: overrides[tag], blocked: blocked, isProxy: isProxy)
            }
            outs.append(o)
        }

        // 清理所有组对被跳过组的引用；父组被清空时也跳过，继续向上传播。
        var changed = true
        var iterations = 0
        let firstMembers = Dictionary(outs.compactMap { o in (o["tag"] as? String).map { ($0, (o["outbounds"] as? [String])?.first ?? "") } },
                                      uniquingKeysWith: { a, _ in a })
        var shrunk: Set<String> = []   // 少了成员的组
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
                let before = members.count
                members.removeAll { skippedGroups.contains($0) }
                if members.isEmpty {
                    skippedGroups.insert(tag)
                    outs.remove(at: i)
                    changed = true
                    continue
                }
                guard members.count < before else { continue }
                shrunk.insert(tag)
                outs[i]["outbounds"] = members
            }
        }

        // 少了成员的组重新定默认项。原则：原本走代理的流量不能悄悄直连；找不到能走到节点的成员就改为拦截。
        // 判断不看用户当前的选择：手动切一下某个组，不该让它的上级组或主选择器换掉。
        let final = Dictionary(outs.compactMap { o in (o["tag"] as? String).map { ($0, o) } }, uniquingKeysWith: { a, _ in a })
        var known: [String: Bool] = [:]
        /// 经这个成员默认能否走到可用的节点。
        func works(_ name: String) -> Bool {
            if let k = known[name] { return k }
            known[name] = false   // 成环
            let result: Bool
            if let g = final[name] {
                let members = g["outbounds"] as? [String] ?? []
                if g["type"] as? String == "selector" {
                    result = defaultWithoutOverride(name, members).map(works) ?? false
                } else {
                    let usable = shrunk.contains(name) ? members.filter(works) : members
                    result = usable.contains(where: works) && !usable.contains(SpecialOutbound.direct)
                }
            } else {
                result = name != SpecialOutbound.direct && name != SpecialOutbound.reject && !blocked.contains(name)
            }
            known[name] = result
            return result
        }
        func defaultWithoutOverride(_ tag: String, _ members: [String]) -> String? {
            if shrunk.contains(tag), let first = firstMembers[tag], !members.contains(first) { return members.first(where: works) }
            return defaultMember(members, override: nil, blocked: blocked, isProxy: isProxy)
        }
        for i in outs.indices {
            guard let tag = outs[i]["tag"] as? String, shrunk.contains(tag),
                  var members = outs[i]["outbounds"] as? [String] else { continue }
            if outs[i]["type"] as? String == "selector" {
                guard let def = outs[i]["default"] as? String, !members.contains(def) else { continue }
                let substitute = members.first(where: works)
                if substitute == nil, !members.contains(SpecialOutbound.reject) { members.insert(SpecialOutbound.reject, at: 0) }
                outs[i]["default"] = substitute ?? SpecialOutbound.reject
            } else {
                members = members.filter(works)   // 自动测速组留着直连的话，测速必是直连胜出
                if members.isEmpty { members = [SpecialOutbound.reject] }
            }
            outs[i]["outbounds"] = members
        }
        // 可作主选择器的组：默认就走到节点的在前，其次是有成员能走到节点的
        let tags = outs.compactMap { $0["tag"] as? String }
        let leading = tags.filter(works)
        let reachable = tags.filter { !leading.contains($0) && (final[$0]?["outbounds"] as? [String] ?? []).contains(where: works) }

        // 如果达到最大迭代次数，可能存在循环依赖（理论上不应发生）
        // 此处静默处理，避免阻塞订阅刷新
        if iterations >= maxIterations {
            // 循环依赖检测：已达到最大迭代次数，可能订阅中存在循环引用
            // 保留当前状态继续处理，避免完全失败
        }

        let relayOuts = relayOrder.compactMap { relays[$0] }.flatMap(\.outbounds)
        return (outs, relayOuts, filterIssues, leading + reachable)
    }
}
