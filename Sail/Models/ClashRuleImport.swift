import Foundation

/// 把 Clash 订阅自带的 rules + rule-providers + proxy-groups 转成 sing-box 路由。
/// - rule-provider（Clash 格式 domain/ipcidr/classical）下载后转成 sing-box rule_set 源文件(本地缓存)，
///   避免把成千上万条域名内联进配置(proxy.txt 就 2.6 万条)。
/// - 确定用不了的规则集（地址 404、mrs 等内核读不了的格式）只跳过引用它的规则，名字记进 route.json 的 `skipped`；
///   临时下载失败则整次放弃、保留旧结果，免得路由悄悄变样。
enum ClashRuleImport {

    // MARK: 对外：转换并落盘

    /// 把订阅的路由转成 sing-box route 片段写进 dir/route.json，rule_set 源文件同目录。
    /// 返回是否产出了规则。hasProxy=false 时丢弃「走代理」类规则。
    @discardableResult
    nonisolated static func build(yaml: String,
                                  into dir: URL,
                                  hasProxy: Bool,
                                  proxyPort: Int?) async -> Bool {
        let clashRules = ClashYAMLParser.rules(yaml)
        guard !clashRules.isEmpty else { return false }
        let providers = ClashYAMLParser.ruleProviders(yaml)

        // 去向直接指向真实组名（该组会作为 selector/url-test 出站被生成）；DIRECT→直连，REJECT→拦截(nil)。
        func outboundFor(_ target: String) -> String? {
            let t = target.trimmingCharacters(in: .whitespaces)
            if t == "DIRECT" { return "direct" }
            if t == "REJECT" || t == "REJECT-DROP" { return nil }
            return t
        }

        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var sbRules: [[String: Any]] = []
        var ruleSetDefs: [[String: Any]] = []
        var seenTags = Set<String>()
        var finalOutbound: String?
        // 确定用不了的规则集。两类分开记：provider 可以恰好叫 geoip-cn
        var skippedProviders: [String] = [], skippedGeo: [String] = []
        func skip(_ name: String, _ list: inout [String]) { if !list.contains(name) { list.append(name) } }
        var rejectRest = false
        var providerTags: [String: String] = [:]   // provider 名 → rule_set tag

        for raw in clashRules {
            let parts = raw.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            guard let type = parts.first?.uppercased() else { continue }

            if type == "MATCH" || type == "FINAL" {
                guard parts.count >= 2 else { continue }
                let out = outboundFor(parts[1])
                rejectRest = out == nil   // final 必须是出站，兜底拦截用末尾的一条全匹配规则表达
                finalOutbound = out ?? "direct"
                continue
            }
            guard parts.count >= 3 else { continue }
            if parts[2] == "PASS" { continue }   // PASS = 跳过本条、继续往下匹配，不是拦截
            let arg = parts[1], out = outboundFor(parts[2])

            switch type {
            case "RULE-SET":
                if skippedProviders.contains(arg) { continue }
                if providerTags[arg] == nil {
                    guard let prov = providers[arg], let url = prov["url"] as? String else { skip(arg, &skippedProviders); continue }
                    let behavior = (prov["behavior"] as? String ?? "classical").lowercased()
                    let format = (prov["format"] as? String ?? "").lowercased()
                    // 文件名带哈希：中文名 sanitize 后会撞在一起
                    let stem = "sub-\(sanitize(arg).prefix(40))-\(fnv1a64(arg))"
                    let file = dir.appendingPathComponent("\(stem).json")
                    let cache = cacheFile(prefix: stem, key: "source|\(behavior)|\(format)|\(url)", ext: "json")
                    // 旧版本的缓存（名字规则不同）：升级后首次下载不顺利时接着用
                    let legacy = cacheFile(prefix: "sub-" + sanitize(arg), key: "source|\(behavior)|\(url)", ext: "json")
                    if !FileManager.default.fileExists(atPath: cache.path), FileManager.default.fileExists(atPath: legacy.path) {
                        _ = copyRuleSet(from: legacy, to: cache)
                    }
                    switch await downloadAndConvert(url, behavior: behavior, format: format, to: file, cacheFile: cache, proxyPort: proxyPort) {
                    case .ready: break
                    case .unusable: skip(arg, &skippedProviders); continue
                    case .transient: return false
                    }
                    // tag 尽量沿用 `sub-名字`：用户的 Mixin 会引用它，改了内核就起不来。只有撞名或过长才带哈希
                    let plain = "sub-" + sanitize(arg)
                    let tag = plain.count <= 100 && !seenTags.contains(plain) ? plain : stem
                    ruleSetDefs.append(["type": "local", "tag": tag, "format": "source", "path": file.lastPathComponent])
                    seenTags.insert(tag)
                    providerTags[arg] = tag
                }
                guard let tag = providerTags[arg] else { continue }
                sbRules.append(withAction(["rule_set": [tag]], out))

            case "GEOIP", "GEOSITE":
                let kind = type.lowercased(), code = arg.lowercased()
                if kind == "geoip" ? isPrivateGeoIP(code) : isPrivateGeo(code) { continue }
                let tag = "\(kind)-\(code)"
                // 不合法的名字直接跳过，不能滤掉字符凑成别的分类
                guard RuleStore.isValidGeoCode(code), !skippedGeo.contains(tag) else { skip(tag, &skippedGeo); continue }
                switch await addGeoRuleSet(tag, kind: kind, into: &ruleSetDefs, seen: &seenTags, dir: dir, proxyPort: proxyPort) {
                case .ready: break
                case .unusable: skip(tag, &skippedGeo); continue
                case .transient: return false
                }
                sbRules.append(withAction(["rule_set": [tag]], out))
                // Clash 会先解析域名再比对 GEOIP（除非写了 no-resolve），sing-box 只比对已经是 IP 的目标。
                // 不能照搬成 resolve 动作：解析后走代理的连接也改按本地解析出的 IP 拨号（丢掉节点侧 DNS），解析失败还会直接断开。
                // 国内这条改为再补一条：目标还是域名时比对内置的国内域名表，不用解析。
                // 已是 IP 的（TUN）不能比对域名：嗅探出的国内域名可能落在境外 IP，Clash 会让它继续往下匹配。
                if tag == "geoip-cn", !parts.dropFirst(3).contains(where: { $0.lowercased() == "no-resolve" }),
                   let local = GeoData.localRuleSet("geosite-cn") {
                    if seenTags.insert("geosite-cn").inserted {
                        ruleSetDefs.append(["type": "local", "tag": "geosite-cn", "format": "binary", "path": local.path])
                    }
                    sbRules.append(withAction(["type": "logical", "mode": "and", "rules": [
                        ["rule_set": ["geosite-cn"]],
                        ["ip_cidr": ["0.0.0.0/0", "::/0"], "invert": true],
                    ] as [[String: Any]]], out))
                }

            default:
                var m = Matchers()
                guard addMatcher(type, arg, into: &m) else { continue }   // 不认识的类型跳过
                for obj in m.ruleObjects() { sbRules.append(withAction(obj, out)) }
            }
        }

        // 出站分组定义（makeConfig 据此 + 订阅节点生成 selector/url-test 出站）。
        var groups: [[String: Any]] = []
        for g in ClashYAMLParser.proxyGroupDefs(yaml) {
            guard let name = ClashYAMLParser.text(g["name"]) else { continue }
            let ctype = (g["type"] as? String ?? "select").lowercased()
            var gd: [String: Any] = [
                "tag": name,
                // select → selector；relay（链式：按顺序逐跳）→ relay，由 ProxyTopology 展开成 detour 链；
                // url-test/fallback/load-balance → urltest
                "type": ctype == "select" ? "selector" : (ctype == "relay" ? "relay" : "urltest"),
                "members": (g["proxies"] as? [Any])?.compactMap { ClashYAMLParser.text($0) } ?? [],
                "useAll": !((g["use"] as? [Any])?.isEmpty ?? true)
                    || ["include-all", "include-all-proxies", "include-all-providers"].contains { g[$0] as? Bool == true },
            ]
            // use/include-all + filter / exclude-filter（正则，按节点名筛选展开的节点池）：现代机场常用
            // Clash 常见 `use:[provider] + filter:香港|HK`，Stash 常见 `include-all:true + filter`。
            // Sail 已把订阅节点拍平成当前订阅节点池，因此两者都展开为当前订阅节点池后按名称正则筛选。
            if let f = g["filter"] as? String, !f.isEmpty { gd["filter"] = f }
            if let ex = g["exclude-filter"] as? String, !ex.isEmpty { gd["excludeFilter"] = ex }
            if gd["type"] as? String == "urltest" {
                gd["url"] = "http://cp.cloudflare.com/generate_204"   // 统一用更普遍可达的地址（运行时 groupOutbounds 也会覆盖）
                let iv = (g["interval"] as? Int) ?? (Int((g["interval"] as? String) ?? "") ?? 300)
                gd["interval"] = "\(iv)s"
                if let tol = g["tolerance"] as? Int { gd["tolerance"] = tol }
            }
            groups.append(gd)
        }

        if rejectRest { sbRules.append(["network": ["tcp", "udp"], "action": "reject"]) }
        var route: [String: Any] = ["rules": sbRules, "rule_set": ruleSetDefs, "groups": groups]
        if let f = finalOutbound { route["final"] = f }
        let skipped = skippedProviders + skippedGeo.filter { !skippedProviders.contains($0) }
        if !skipped.isEmpty { route["skipped"] = skipped }
        guard !sbRules.isEmpty || finalOutbound != nil,
              let data = try? JSONSerialization.data(withJSONObject: route) else { return false }
        try? data.write(to: dir.appendingPathComponent("route.json"), options: .atomic)
        return true
    }

    /// 读回某订阅已转换的 route 片段（makeConfig 用）。
    nonisolated static func importedRoute(dir: URL)
        -> (rules: [[String: Any]], ruleSet: [[String: Any]], final: String?, groups: [[String: Any]])? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("route.json")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let ruleSet = normalizeLocalRuleSetPaths(
            obj["rule_set"] as? [[String: Any]] ?? [],
            dir: dir)
        let normalized = normalizePrivateGeoIP(
            rules: obj["rules"] as? [[String: Any]] ?? [],
            ruleSet: ruleSet)
        return (normalized.rules.compactMap(dropInvalidValues),
                normalized.ruleSet,
                obj["final"] as? String,
                obj["groups"] as? [[String: Any]] ?? [])
    }

    /// 上次导入时确定用不了、被跳过的规则集名字（给界面提示）。
    nonisolated static func skippedRuleSets(dir: URL) -> [String] {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("route.json")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        return obj["skipped"] as? [String] ?? []
    }

    /// 旧版本落盘的规则未校验网段 / 端口：读取时滤掉非法值，整项都非法则丢掉该规则。
    private nonisolated static func dropInvalidValues(_ rule: [String: Any]) -> [String: Any]? {
        var r = rule
        for key in ["ip_cidr", "source_ip_cidr"] {
            guard let values = r[key] as? [String] else { continue }
            let valid = values.compactMap(CIDR.normalized)
            guard !valid.isEmpty else { return nil }
            r[key] = valid
        }
        if let ports = r["port"] as? [Int] {
            let valid = ports.filter { (1...65535).contains($0) }
            guard !valid.isEmpty else { return nil }
            r["port"] = valid
        }
        return r
    }

    /// 清洗转换生成的规则集文件（旧版本写入时未校验网段 / 端口）。确有改动并写回 → true。
    @discardableResult
    nonisolated static func repairSource(_ file: URL) -> Bool {
        guard let data = try? Data(contentsOf: file),
              var obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rules = obj["rules"] as? [[String: Any]] else { return false }
        let cleaned = rules.compactMap(dropInvalidValues)
        guard !NSArray(array: cleaned).isEqual(to: rules) else { return false }
        obj["rules"] = cleaned
        guard let out = try? JSONSerialization.data(withJSONObject: obj) else { return false }
        return (try? out.write(to: file, options: .atomic)) != nil
    }

    // MARK: 去向注入

    private nonisolated static func withAction(_ rule: [String: Any], _ outbound: String?) -> [String: Any] {
        var r = rule
        if let o = outbound { r["outbound"] = o } else { r["action"] = "reject" }
        return r
    }

    /// 一个规则集的准备结果：可用 / 确定用不了（跳过相关规则）/ 临时失败（放弃本次导入，保留旧结果）。
    private enum Outcome { case ready, unusable, transient }

    private nonisolated static func addGeoRuleSet(_ tag: String,
                                                  kind: String,
                                                  into defs: inout [[String: Any]],
                                                  seen: inout Set<String>,
                                                  dir: URL,
                                                  proxyPort: Int?) async -> Outcome {
        guard !seen.contains(tag) else { return .ready }
        let file = dir.appendingPathComponent("\(tag).srs")
        let url = "https://raw.githubusercontent.com/SagerNet/sing-\(kind)/rule-set/\(tag).srs"
        let cache = cacheFile(prefix: tag, key: "binary|\(url)", ext: "srs")
        let outcome = await downloadSRS(url, to: file, cacheFile: cache, proxyPort: proxyPort)
        if outcome == .ready {
            defs.append(["type": "local", "tag": tag, "format": "binary", "path": file.lastPathComponent])
            seen.insert(tag)
            return .ready
        }
        // 已有全局本地副本时兜底使用，仍避免运行期 remote rule_set 初始化导致内核 FATAL。
        if let local = GeoData.localRuleSet(tag) {
            defs.append(["type": "local", "tag": tag, "format": "binary", "path": local.path])
            seen.insert(tag)
            return .ready
        }
        return outcome
    }

    private nonisolated static var ruleSetCacheDir: URL {
        KernelPaths.supportDir.appendingPathComponent("ruleset-cache", isDirectory: true)
    }

    private nonisolated static func cacheFile(prefix: String, key: String, ext: String) -> URL {
        ruleSetCacheDir.appendingPathComponent("\(prefix)-\(fnv1a64(key)).\(ext)")
    }

    private nonisolated static func fnv1a64(_ text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return String(hash, radix: 16)
    }

    private nonisolated static func copyRuleSet(from source: URL, to dest: URL) -> Bool {
        let tmp = dest.deletingLastPathComponent()
            .appendingPathComponent(".\(dest.lastPathComponent).tmp-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: tmp)
            try FileManager.default.copyItem(at: source, to: tmp)
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: tmp, to: dest)
            return true
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            return false
        }
    }

    private nonisolated static func restoreCachedSRS(_ cacheFile: URL, to file: URL) -> Bool {
        FileManager.default.fileExists(atPath: cacheFile.path)
            && isValidSRS(cacheFile)
            && copyRuleSet(from: cacheFile, to: file)
    }

    private nonisolated static func restoreCachedSource(_ cacheFile: URL, to file: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: cacheFile.path), copyRuleSet(from: cacheFile, to: file) else { return false }
        repairSource(file)   // 缓存可能是旧版本写的
        return true
    }

    private nonisolated static func normalizeLocalRuleSetPaths(_ ruleSet: [[String: Any]], dir: URL) -> [[String: Any]] {
        ruleSet.map { set in
            guard (set["type"] as? String) == "local",
                  let path = set["path"] as? String else { return set }
            if path.hasPrefix("/") && FileManager.default.fileExists(atPath: path) { return set }
            let fallback = dir.appendingPathComponent(URL(fileURLWithPath: path).lastPathComponent)
            // 指向内置 geo 的存的是绝对路径：数据迁到别的用户目录后要重新定位
            guard let found = FileManager.default.fileExists(atPath: fallback.path) ? fallback
                    : (set["tag"] as? String).flatMap({ GeoData.localRuleSet($0) }) else { return set }
            var fixed = set
            fixed["path"] = found.path
            return fixed
        }
    }

    private nonisolated static func downloadSRS(_ urlString: String,
                                                to file: URL,
                                                cacheFile: URL,
                                                proxyPort: Int?) async -> Outcome {
        switch await RuleSetFetch.get(urlString, proxyPort: proxyPort) {
        case .ok(let data):
            if RuleSetFetch.isSRS(data), await usable(data), (try? data.write(to: file, options: .atomic)) != nil {
                _ = copyRuleSet(from: file, to: cacheFile)
                return .ready
            }
            return restoreCachedSRS(cacheFile, to: file) ? .ready : .transient   // 200 但不是规则集：多为限速页
        case .notFound: return restoreCachedSRS(cacheFile, to: file) ? .ready : .unusable
        case .failed: return restoreCachedSRS(cacheFile, to: file) ? .ready : .transient
        }
    }

    /// 内核能否读这份规则集（截断的下载只有它查得出来）；无从判断时放行。
    private nonisolated static func usable(_ data: Data) async -> Bool {
        if case .failed = await RuleSetFetch.probe(data, format: "binary") { return false }
        return true
    }

    private nonisolated static func isValidSRS(_ file: URL) -> Bool {
        (try? Data(contentsOf: file)).map(RuleSetFetch.isSRS) ?? false
    }

    private nonisolated static func isPrivateGeoIP(_ code: String) -> Bool {
        code == "private" || code == "lan"
    }

    private nonisolated static func isPrivateGeo(_ code: String) -> Bool {
        code == "private"
    }

    private nonisolated static func normalizePrivateGeoIP(rules: [[String: Any]], ruleSet: [[String: Any]])
        -> (rules: [[String: Any]], ruleSet: [[String: Any]]) {
        let privateTags = Set(["geoip-private", "geoip-lan", "geosite-private"])
        let filteredRuleSet = ruleSet.filter { set in
            guard let tag = set["tag"] as? String else { return true }
            return !privateTags.contains(tag)
        }
        var normalizedRules: [[String: Any]] = []
        for rule in rules {
            guard let tags = rule["rule_set"] as? [String],
                  tags.contains(where: { privateTags.contains($0) }) else {
                normalizedRules.append(rule)
                continue
            }
            let remaining = tags.filter { !privateTags.contains($0) }
            if !remaining.isEmpty {
                var kept = rule
                kept["rule_set"] = remaining
                normalizedRules.append(kept)
            }
        }
        return (normalizedRules, filteredRuleSet)
    }

    // MARK: Clash 规则体 → sing-box matcher

    private struct Matchers {
        var domain: [String] = [], domainSuffix: [String] = [], domainKeyword: [String] = []
        var ipCidr: [String] = [], process: [String] = [], sourceIPCidr: [String] = []
        var port: [Int] = []

        nonisolated init() {}

        nonisolated func ruleObjects() -> [[String: Any]] {
            var r: [[String: Any]] = []
            if !domain.isEmpty { r.append(["domain": domain]) }
            if !domainSuffix.isEmpty { r.append(["domain_suffix": domainSuffix]) }
            if !domainKeyword.isEmpty { r.append(["domain_keyword": domainKeyword]) }
            if !ipCidr.isEmpty { r.append(["ip_cidr": ipCidr]) }
            if !process.isEmpty { r.append(["process_name": process]) }
            if !sourceIPCidr.isEmpty { r.append(["source_ip_cidr": sourceIPCidr]) }
            if !port.isEmpty { r.append(["port": port]) }
            return r
        }
    }

    /// 把一条 Clash 规则体(TYPE, arg)累加进 matcher；识别返回 true。
    private nonisolated static func addMatcher(_ type: String, _ arg: String, into m: inout Matchers) -> Bool {
        switch type.uppercased() {
        case "DOMAIN": m.domain.append(arg)
        case "DOMAIN-SUFFIX": m.domainSuffix.append(arg)
        case "DOMAIN-KEYWORD": m.domainKeyword.append(arg)
        // 一个非法网段 / 端口会让内核拒绝整份配置：当作不认识的规则丢弃
        case "IP-CIDR", "IP-CIDR6": if let c = CIDR.normalized(arg) { m.ipCidr.append(c) } else { return false }
        case "PROCESS-NAME": m.process.append(arg)
        case "SRC-IP-CIDR": if let c = CIDR.normalized(arg) { m.sourceIPCidr.append(c) } else { return false }
        case "DST-PORT": if let p = Int(arg), (1...65535).contains(p) { m.port.append(p) } else { return false }
        default: return false
        }
        return true
    }

    // MARK: rule-provider 下载 + 转 sing-box rule_set 源

    private nonisolated static func downloadAndConvert(_ urlString: String,
                                                       behavior: String,
                                                       format: String,
                                                       to file: URL,
                                                       cacheFile: URL,
                                                       proxyPort: Int?) async -> Outcome {
        let ext = URL(string: urlString)?.pathExtension.lowercased() ?? ""
        if format == "mrs" || (format.isEmpty && ext == "mrs") { return .unusable }   // mihomo 私有二进制格式，内核读不了
        let data: Data
        switch await RuleSetFetch.get(urlString, proxyPort: proxyPort) {
        case .ok(let d): data = d
        case .notFound: return restoreCachedSource(cacheFile, to: file) ? .ready : .unusable
        case .failed: return restoreCachedSource(cacheFile, to: file) ? .ready : .transient
        }
        guard let text = String(data: data, encoding: .utf8) else {
            return restoreCachedSource(cacheFile, to: file) ? .ready : .unusable
        }
        // 按内容认格式：有 `payload:` 就是 YAML（不少 .txt 其实是 YAML）；否则声明或扩展名是纯文本的按每行一条
        let isText = format == "text" || (format.isEmpty && ["txt", "list", "conf"].contains(ext))
        var entries = payloadEntries(text)
        if entries.isEmpty, isText { entries = textEntries(text) }

        var m = Matchers()
        for entry in entries {
            switch behavior {
            case "domain":
                if entry.hasPrefix("+.") { m.domainSuffix.append(String(entry.dropFirst(2))) }
                else if entry.hasPrefix("*.") { m.domainSuffix.append(String(entry.dropFirst(2))) }
                else if entry.hasPrefix(".") { m.domainSuffix.append(entry) }   // 只含子域名，两边写法一致
                else { m.domain.append(entry) }
            case "ipcidr":
                if let c = CIDR.normalized(entry) { m.ipCidr.append(c) }
            default: // classical：每条是「TYPE,arg[,...]」
                let p = entry.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                if p.count >= 2 { _ = addMatcher(p[0], p[1], into: &m) }
            }
        }
        let objs = m.ruleObjects()
        guard !objs.isEmpty,
              let out = try? JSONSerialization.data(withJSONObject: ["version": 2, "rules": objs]) else {
            return restoreCachedSource(cacheFile, to: file) ? .ready : .unusable   // 内容里没有一条能用的
        }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (try? out.write(to: file, options: .atomic)) != nil else {
            return restoreCachedSource(cacheFile, to: file) ? .ready : .transient
        }
        _ = copyRuleSet(from: file, to: cacheFile)
        return .ready
    }

    /// 纯文本规则集：每行一条，`#` / `//` / `;` 开头是注释；网页等不是规则的内容 → 空。
    private nonisolated static func textEntries(_ text: String) -> [String] {
        guard text.first(where: { !$0.isWhitespace }) != "<" else { return [] }
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            var v = line.trimmingCharacters(in: .whitespaces)
            if v.isEmpty || v.hasPrefix("#") || v.hasPrefix("//") || v.hasPrefix(";") { return nil }
            if let c = v.range(of: " #") { v = String(v[..<c.lowerBound]).trimmingCharacters(in: .whitespaces) }
            return v
        }
    }

    /// 取 Clash provider 的 payload 列表项（`payload:` 下的 `- 'x'` 行；去引号）。纯行解析，足够稳。
    private nonisolated static func payloadEntries(_ text: String) -> [String] {
        var out: [String] = []
        var inPayload = false
        for line in text.split(whereSeparator: \.isNewline) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t == "payload:" || t.hasPrefix("payload:") { inPayload = true; continue }
            guard inPayload, t.hasPrefix("-") else {
                if !t.isEmpty && !t.hasPrefix("-") && !t.hasPrefix("#") && inPayload { break } // 离开 payload 块
                continue
            }
            var v = t.dropFirst().trimmingCharacters(in: .whitespaces)
            if let q = v.first, q == "'" || q == "\"" {
                v = String(v.dropFirst().prefix { $0 != q })
            } else if let c = v.range(of: " #") {
                v = String(v[..<c.lowerBound]).trimmingCharacters(in: .whitespaces)
            }
            if !v.isEmpty { out.append(v) }
        }
        return out
    }

    /// rule_set tag 只留合法字符。
    private nonisolated static func sanitize(_ s: String) -> String {
        String(s.lowercased().map { ($0.isLetter && $0.isASCII) || $0.isNumber || $0 == "-" ? $0 : "-" })
    }
}
