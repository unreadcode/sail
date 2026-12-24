import Foundation
import Observation

/// 规则匹配方式。
enum RuleMatch: String, Codable, CaseIterable, Identifiable {
    case domainSuffix, domainKeyword, domain, ipCIDR, geosite, geoip
    case processName, port, proto
    case ruleSetURL
    case inline
    var id: String { rawValue }
    nonisolated var label: String {
        switch self {
        case .domainSuffix: String(localized: "域名后缀")
        case .domainKeyword: String(localized: "域名关键词")
        case .domain: String(localized: "完整域名")
        case .ipCIDR: String(localized: "IP 段")
        case .geosite: String(localized: "GeoSite 分类")
        case .geoip: String(localized: "GeoIP 分类")
        case .processName: String(localized: "进程名")
        case .port: String(localized: "端口")
        case .proto: String(localized: "协议")
        case .ruleSetURL: String(localized: "规则集 URL")
        case .inline: String(localized: "INLINE 复合")
        }
    }
    nonisolated var singBoxKey: String {
        switch self {
        case .domainSuffix: "domain_suffix"
        case .domainKeyword: "domain_keyword"
        case .domain: "domain"
        case .ipCIDR: "ip_cidr"
        case .geosite, .geoip, .ruleSetURL: "rule_set"
        case .processName: "process_name"
        case .port: "port"
        case .proto: "protocol"
        case .inline: ""   // 不走通用 key，整段 JSON 即规则
        }
    }

    nonisolated init?(singBoxKey: String) {
        switch singBoxKey {
        case Self.domainSuffix.singBoxKey: self = .domainSuffix
        case Self.domainKeyword.singBoxKey: self = .domainKeyword
        case Self.domain.singBoxKey: self = .domain
        case Self.ipCIDR.singBoxKey: self = .ipCIDR
        case Self.processName.singBoxKey: self = .processName
        case Self.port.singBoxKey: self = .port
        case Self.proto.singBoxKey: self = .proto
        default: return nil
        }
    }

    var placeholder: String {
        switch self {
        case .domainSuffix: "example.com"
        case .domainKeyword: "google"
        case .domain: "www.example.com"
        case .ipCIDR: "192.168.0.0/16"
        case .geosite: "netflix / telegram / google"
        case .geoip: "cn / us / jp"
        case .processName: String(localized: "Telegram / qBittorrent（可逗号分隔多个）")
        case .port: "443 / 80,443 / 6881-6889"
        case .proto: "tls / http / quic / bittorrent / dns"
        case .ruleSetURL: "https://example.com/rules/ads.srs"
        case .inline: #"{"domain_suffix":["ads.com"],"port":[80,443]}"#
        }
    }
    /// 多个值的输入说明（逗号分隔）。
    var hint: String? {
        switch self {
        case .processName: String(localized: "应用进程名（含 .app 后缀或可执行名），多个用逗号分隔。")
        case .port: String(localized: "目标端口；单个、逗号分隔多个，或 起-止 区间（如 6881-6889）。")
        case .proto: String(localized: "嗅探出的应用层协议，多个用逗号分隔。")
        case .ruleSetURL: String(localized: "远程 rule-set 下载地址（.srs 二进制 / .json 源格式），自动下载并参与分流。下载经当前代理。")
        case .inline: String(localized: #"直接写一段 sing-box route 规则 JSON（匹配条件）。支持多条件并列与 logical 复合，如 {"type":"logical","mode":"and","rules":[…]}。去向用下方选择，或在 JSON 里自带 outbound/action。"#)
        default: nil
        }
    }
    /// INLINE：整段 JSON 即规则，不套通用键。
    var isInline: Bool { self == .inline }
    var isGeo: Bool { self == .geosite || self == .geoip }
}

/// 规则命中后的去向。
enum RuleAction: String, Codable, CaseIterable, Identifiable {
    case proxy, direct, reject
    var id: String { rawValue }
    nonisolated var label: String {
        switch self {
        case .proxy: String(localized: "代理")
        case .direct: String(localized: "直连")
        case .reject: String(localized: "拦截")
        }
    }
}

struct RoutingRule: Codable, Identifiable, Equatable {
    var id = UUID()
    var match: RuleMatch = .domainSuffix
    var value: String = ""
    var action: RuleAction = .proxy
    var outbound: String? = nil
    var enabled: Bool = true
    /// 去向 = 指定订阅（多订阅分流）：命中后走该订阅（组装配置时把它加载成一个分组，见 ProxyTopology extras）。
    /// 优先于 outbound / action。Optional → 旧数据可解码。
    var subscriptionID: UUID? = nil

    nonisolated var targetLabel: String {
        let target = outbound?.trimmingCharacters(in: .whitespaces)
        return target?.isEmpty == false ? target! : action.label
    }

    nonisolated var targetColorKey: String {
        outbound?.trimmingCharacters(in: .whitespaces).isEmpty == false ? "proxy" : action.rawValue
    }
}

/// 用户手动维护的分流规则。注入运行配置后即时重启生效。
@MainActor
@Observable
final class RuleStore {
    static let shared = RuleStore()

    private(set) var rules: [RoutingRule] = []

    private var fileURL: URL { KernelPaths.supportDir.appendingPathComponent("rules.json") }

    private init() { load() }

    func add(_ rule: RoutingRule) { rules.append(rule); persistAndApply() }

    func update(_ rule: RoutingRule) {
        guard let i = rules.firstIndex(where: { $0.id == rule.id }) else { return }
        rules[i] = rule
        persistAndApply()
    }

    func remove(_ id: UUID) { rules.removeAll { $0.id == id }; persistAndApply() }

    func moveVisible(_ visibleIDs: [UUID], fromOffsets: IndexSet, toOffset: Int) {
        let uniqueVisibleIDs = Set(visibleIDs)
        if uniqueVisibleIDs.count != visibleIDs.count {
            // 检测到重复 ID，先修复数据
            let repaired = ensureUniqueRuleIDs()
            save()
            if repaired {
                // ID 已修复，但本次操作的 visibleIDs 已失效（ID 已被重新生成）
                // 不静默丢弃操作，而是返回让 UI 刷新后用户可重试
                // TODO: 未来可考虑添加通知机制告知 UI 数据已修复
                return
            }
        }
        guard !visibleIDs.isEmpty else { return }
        var reorderedVisibleIDs = visibleIDs
        let moving = fromOffsets.sorted().map { reorderedVisibleIDs[$0] }
        for index in fromOffsets.sorted(by: >) {
            reorderedVisibleIDs.remove(at: index)
        }
        let removedBeforeDestination = fromOffsets.filter { $0 < toOffset }.count
        let adjustedDestination = max(0, min(toOffset - removedBeforeDestination, reorderedVisibleIDs.count))
        reorderedVisibleIDs.insert(contentsOf: moving, at: adjustedDestination)
        let visibleSet = uniqueVisibleIDs
        let byID = Dictionary(uniqueKeysWithValues: rules.map { ($0.id, $0) })
        var nextVisibleIndex = 0
        for index in rules.indices where visibleSet.contains(rules[index].id) {
            guard nextVisibleIndex < reorderedVisibleIDs.count,
                  let replacement = byID[reorderedVisibleIDs[nextVisibleIndex]] else { continue }
            rules[index] = replacement
            nextVisibleIndex += 1
        }
        persistAndApply()
    }

    func setEnabled(_ id: UUID, _ on: Bool) {
        guard let i = rules.firstIndex(where: { $0.id == id }) else { return }
        rules[i].enabled = on
        persistAndApply()
    }

    /// 转成 sing-box route 规则（按列表顺序）。代理类规则仅在有代理出站时才加入，去向 = 主选择器 tag。
    /// proxyTag 为 nil 表示无可用代理出站（跳过所有「走代理」规则）。
    /// subscriptionTags：「走订阅」规则引用的订阅 ID → 该订阅分组 tag（当前订阅映射到主选择器）；查不到则跳过该规则。
    func singBoxRules(proxyTag: String?, validOutboundTags: Set<String> = [],
                      subscriptionTags: [UUID: String] = [:]) -> [[String: Any]] {
        var out: [[String: Any]] = []
        for r in rules where r.enabled {
            let v = r.value.trimmingCharacters(in: .whitespaces)
            guard !v.isEmpty else { continue }
            var dict: [String: Any]
            var applyAction = true   // INLINE 自带去向时不再注入下方选择的 action
            switch r.match {
            case .inline:
                guard let d = v.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                      !obj.isEmpty else { continue }
                dict = obj
                if obj["outbound"] != nil || obj["action"] != nil { applyAction = false }
            case .geosite:
                let code = v.lowercased()
                guard Self.isValidGeoCode(code) else { continue }
                dict = ["rule_set": ["geosite-\(code)"]]
            case .geoip:
                let code = v.lowercased()
                guard Self.isValidGeoCode(code) else { continue }
                dict = ["rule_set": ["geoip-\(code)"]]
            case .processName:
                let names = Self.splitList(v)
                guard !names.isEmpty else { continue }
                dict = ["process_name": names]
            case .proto:
                let protos = Self.splitList(v).map { $0.lowercased() }
                guard !protos.isEmpty else { continue }
                dict = ["protocol": protos]
            case .port:
                let (ports, ranges) = Self.parsePorts(v)
                guard !ports.isEmpty || !ranges.isEmpty else { continue }
                dict = [:]
                if !ports.isEmpty { dict["port"] = ports }
                if !ranges.isEmpty { dict["port_range"] = ranges }
            case .ruleSetURL:
                guard let tag = Self.ruleSetTag(v) else { continue }
                dict = ["rule_set": [tag]]
            case .ipCIDR:
                // 一个非法网段会让整份配置起不来：逐项规整，丢掉不合法的
                let cidrs = CIDR.items(in: v).compactMap(CIDR.normalized)
                guard !cidrs.isEmpty else { continue }
                dict = ["ip_cidr": cidrs]
            case .domain, .domainSuffix, .domainKeyword:
                let values = Self.splitList(v)
                guard !values.isEmpty else { continue }
                dict = [r.match.singBoxKey: values]
            }
            if applyAction {
                if let sid = r.subscriptionID {
                    // 订阅已删除 / 无节点 → 该规则失效（跳过），不让配置指向不存在的出站。
                    guard let tag = subscriptionTags[sid] else { continue }
                    dict["outbound"] = tag
                } else if let target = r.outbound?.trimmingCharacters(in: .whitespaces), !target.isEmpty {
                    guard validOutboundTags.contains(target) else { continue }
                    dict["outbound"] = target
                } else {
                    switch r.action {
                    case .proxy:
                        guard let pt = proxyTag else { continue }
                        dict["outbound"] = pt
                    case .direct:
                        dict["outbound"] = "direct"
                    case .reject:
                        dict["action"] = "reject"
                    }
                }
            }
            out.append(dict)
        }
        return out
    }

    /// 启用的「走订阅」规则引用到的订阅 ID（组装配置时需额外加载这些订阅的节点）。
    var referencedSubscriptionIDs: Set<UUID> {
        Set(rules.filter { $0.enabled }.compactMap(\.subscriptionID))
    }

    /// 保存前校验规则内容，返回给用户看的错误；nil = 可用。INLINE 交给内核判断（字段、正则语法等只有它说了算）。
    static func validationError(match: RuleMatch, value: String) async -> String? {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        switch match {
        case .ipCIDR:
            let bad = CIDR.invalidItems(in: v)
            return bad.isEmpty ? nil : String(localized: "无效的 IP / 网段：\(bad.prefix(3).joined(separator: ", "))")
        case .geosite, .geoip:
            return isValidGeoCode(v.lowercased()) ? nil : String(localized: "分类名只能包含字母、数字和 -")
        case .port:
            let bad = splitList(v).filter { let (p, r) = parsePorts($0); return p.isEmpty && r.isEmpty }
            return bad.isEmpty ? nil : String(localized: "端口格式无效：\(bad.prefix(3).joined(separator: ", "))")
        case .ruleSetURL:
            return normalizedURL(v) != nil ? nil : String(localized: "规则集 URL 需为 http(s) 地址")
        case .inline:
            guard let d = v.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return String(localized: "JSON 语法错误") }
            guard case .failed(let reason) = await ConfigCheck.run(inlineProbeConfig(obj)) else { return nil }
            return String(localized: "内核不接受这条规则：\(reason)")
        case .domain, .domainSuffix, .domainKeyword, .processName, .proto:
            return nil
        }
    }

    /// 规则（含 logical 子规则）引用的规则集、出站、DNS 服务器 tag。
    static func references(in rule: [String: Any]) -> (ruleSets: Set<String>, outbounds: Set<String>, servers: Set<String>) {
        var sets = Set<String>(), outs = Set<String>(), servers = Set<String>()
        func strings(_ v: Any?) -> [String] { (v as? String).map { [$0] } ?? (v as? [String]) ?? [] }
        func walk(_ r: [String: Any]) {
            sets.formUnion(strings(r["rule_set"]))
            outs.formUnion(strings(r["outbound"]))
            servers.formUnion(strings(r["server"]))
            for sub in r["rules"] as? [[String: Any]] ?? [] { walk(sub) }
        }
        walk(rule)
        return (sets, outs, servers)
    }

    /// 只含这一条规则的最小配置。规则引用的出站 / 规则集 / DNS 服务器补成占位定义：它们在真实配置里由别处提供，
    /// 这里只查规则本身写得对不对。引用的名字当时是否真的存在随订阅而变，由启动前校验把关（KernelRunner.checkedConfig）。
    static func inlineProbeConfig(_ rule: [String: Any]) -> [String: Any] {
        var rule = rule
        if rule["outbound"] == nil, rule["action"] == nil { rule["outbound"] = SpecialOutbound.direct }
        var (sets, outs, servers) = references(in: rule)
        outs.insert(SpecialOutbound.direct)
        var config: [String: Any] = [
            "outbounds": outs.sorted().map { ["type": "direct", "tag": $0] },
            "route": ["rules": [rule],
                      "rule_set": sets.sorted().map { ["type": "inline", "tag": $0, "rules": [["domain": ["example.com"]]]] as [String: Any] }]
                as [String: Any],
        ]
        if !servers.isEmpty { config["dns"] = ["servers": servers.sorted().map { ["type": "local", "tag": $0] }] }
        return config
    }

    /// geo 分类码合法字符：小写字母 / 数字 / 连字符（如 cn、google、category-ads-all）。
    /// 非法字符（空格、斜杠、`..` 等）会拼出畸形 rule_set tag 或 URL，让整份 sing-box 配置启动失败、所有规则连带失效，故直接跳过。
    private static func isValidGeoCode(_ v: String) -> Bool {
        !v.isEmpty && v.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") }
    }

    /// 逗号分隔 → 去空去重的字符串数组。
    private static func splitList(_ s: String) -> [String] {
        var seen = Set<String>()
        return s.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// 解析端口输入：单个/逗号分隔的整数进 port，起-止（或起:止）区间进 port_range（sing-box 格式 "start:end"）。
    private static func parsePorts(_ s: String) -> (ports: [Int], ranges: [String]) {
        var ports: [Int] = []
        var ranges: [String] = []
        for tok in s.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !tok.isEmpty {
            if tok.contains("-") || tok.contains(":") {
                let parts = tok.split(whereSeparator: { $0 == "-" || $0 == ":" }).map { $0.trimmingCharacters(in: .whitespaces) }
                if parts.count == 2, let a = Int(parts[0]), let b = Int(parts[1]),
                   a <= b, (1...65535).contains(a), (1...65535).contains(b) {
                    ranges.append("\(a):\(b)")
                }
            } else if let p = Int(tok), (1...65535).contains(p) {
                ports.append(p)
            }
        }
        return (Array(Set(ports)).sorted(), Array(Set(ranges)).sorted())
    }

    /// geo 规则用到的远程 rule_set 定义（去重）；下载走主选择器（无代理则直连）。
    func geoRuleSets(proxyTag: String?) -> [[String: Any]] {
        let detour = proxyTag ?? "direct"
        var seen = Set<String>()
        var out: [[String: Any]] = []
        for r in rules where r.enabled && r.match.isGeo {
            if r.action == .proxy && proxyTag == nil { continue }
            let v = r.value.trimmingCharacters(in: .whitespaces).lowercased()
            guard Self.isValidGeoCode(v) else { continue }
            let tag: String, url: String
            if r.match == .geosite {
                tag = "geosite-\(v)"
                url = "https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-\(v).srs"
            } else {
                tag = "geoip-\(v)"
                url = "https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set/geoip-\(v).srs"
            }
            guard seen.insert(tag).inserted else { continue }
            // 本地优先：已内置/已下载到本地的分类（如 geosite-category-ads-all、geo*-cn）用 local，免去启动远程下载（避免节点不通时内核起不来）
            if let local = GeoData.localRuleSet(tag) {
                out.append(["type": "local", "tag": tag, "format": "binary", "path": local.path])
            } else {
                out.append(["type": "remote", "tag": tag, "format": "binary", "url": url, "download_detour": detour])
            }
        }
        return out
    }

    /// 用户自定义远程规则集（ruleSetURL）需要的 rule_set 定义（去重）；下载走主选择器（无代理则直连）。
    func customRuleSets(proxyTag: String?) -> [[String: Any]] {
        let detour = proxyTag ?? "direct"
        var seen = Set<String>()
        var out: [[String: Any]] = []
        for r in rules where r.enabled && r.match == .ruleSetURL {
            if r.action == .proxy && proxyTag == nil { continue }
            guard let url = Self.normalizedURL(r.value), let tag = Self.ruleSetTag(url) else { continue }
            guard seen.insert(tag).inserted else { continue }
            // .json 用 source 格式，其余（.srs 等）按 binary
            let format = url.lowercased().hasSuffix(".json") ? "source" : "binary"
            out.append(["type": "remote", "tag": tag, "format": format, "url": url, "download_detour": detour])
        }
        return out
    }

    /// 由 URL 生成稳定且合法的 rule_set tag（FNV-1a-32 → "user-<hex>"），
    /// 保证 singBoxRules 引用与 customRuleSets 定义在同一份配置里一致。
    private static func ruleSetTag(_ s: String) -> String? {
        guard let url = normalizedURL(s) else { return nil }
        var hash: UInt32 = 2166136261
        for b in url.utf8 { hash = (hash ^ UInt32(b)) &* 16777619 }
        return "user-" + String(hash, radix: 16)
    }

    /// 校验并规整为 http(s) URL；非法返回 nil（避免拼出畸形配置导致整体启动失败）。
    private static func normalizedURL(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard let u = URL(string: t), let scheme = u.scheme?.lowercased(),
              scheme == "http" || scheme == "https", u.host != nil else { return nil }
        return t
    }

    private func persistAndApply() {
        save()
        Task { await KernelRunner.shared.restartIfConfigChanged() }
    }

    private func load() {
        var repaired = false
        if let data = try? Data(contentsOf: fileURL) {
            do {
                rules = try JSONDecoder().decode([RoutingRule].self, from: data)
                repaired = ensureUniqueRuleIDs()
            } catch {
                // 文件存在但解码失败（损坏/字段不兼容）：备份原文件，避免随后 save() 用空数据覆盖
                let backup = fileURL.appendingPathExtension("corrupt")
                try? FileManager.default.removeItem(at: backup)
                try? FileManager.default.copyItem(at: fileURL, to: backup)
            }
        }
        // 仅首次（从未种过）且为空时，写入两条默认手动规则；
        // 之后即使用户清空也不再补，尊重其选择。
        let key = "rulesSeeded"
        if !UserDefaults.standard.bool(forKey: key) {
            UserDefaults.standard.set(true, forKey: key)
            if rules.isEmpty {
                rules = [
                    RoutingRule(match: .geoip, value: "cn", action: .direct),          // 国内 IP 直连
                    RoutingRule(match: .geosite, value: "category-ads-all", action: .reject),  // 广告/追踪拦截（内置本地规则集）
                ]
                save()
            }
        }
        if repaired { save() }
    }

    @discardableResult
    private func ensureUniqueRuleIDs() -> Bool {
        var seen = Set<UUID>()
        var changed = false
        for index in rules.indices {
            if seen.insert(rules[index].id).inserted { continue }
            var rule = rules[index]
            repeat {
                rule.id = UUID()
            } while seen.contains(rule.id)
            seen.insert(rule.id)
            rules[index] = rule
            changed = true
        }
        return changed
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: KernelPaths.supportDir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(rules)
            let tmp = fileURL.appendingPathExtension("tmp")
            try data.write(to: tmp)
            if FileManager.default.fileExists(atPath: fileURL.path) { try FileManager.default.removeItem(at: fileURL) }
            try FileManager.default.moveItem(at: tmp, to: fileURL)
        } catch { /* 尽力而为 */ }
    }
}
