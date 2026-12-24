import Foundation

/// 解析 Clash / Clash.Meta 订阅（YAML）中的 proxies，并把字段映射到 sing-box 出站。
/// 自带一个面向 Clash proxies 子集的迷你 YAML 解析器（支持块/流两种风格、缩进嵌套）。
/// 纯 Foundation，便于命令行独立测试。
enum ClashYAMLParser {
    /// 是否看起来是 Clash YAML（而非 base64 分享链接订阅）。
    nonisolated static func looksLikeClash(_ text: String) -> Bool {
        // `\r\n` 在 Swift 里是一个字符，直接找 "\nproxies:" 会漏掉 CRLF 文件
        text.hasPrefix("proxies:") || text.split(whereSeparator: \.isNewline).contains { $0.hasPrefix("proxies:") }
            || text.contains("proxy-providers:") || text.contains("proxy-groups:")
    }

    /// 解析 proxies 列表为节点。
    nonisolated static func parseProxies(_ yaml: String) -> [ProxyNode] {
        guard let value = topLevelValue(named: "proxies", in: yaml),
              let list = value as? [Any] else { return [] }
        // 顶层 global-client-fingerprint：节点未写 client-fingerprint 时的默认指纹（mihomo 语义）。
        let globalFP = str(topLevelValue(named: "global-client-fingerprint", in: yaml))
        return list.compactMap { ($0 as? [String: Any]).flatMap { node(from: $0, globalFP: globalFP) } }
    }

    /// 订阅自带的路由：rules（规则字符串数组）。
    nonisolated static func rules(_ yaml: String) -> [String] {
        (topLevelValue(named: "rules", in: yaml) as? [Any])?.compactMap { $0 as? String } ?? []
    }

    /// rule-providers：名称 → { type / behavior / url / format … }。
    nonisolated static func ruleProviders(_ yaml: String) -> [String: [String: Any]] {
        guard let v = topLevelValue(named: "rule-providers", in: yaml) as? [String: Any] else { return [:] }
        var out: [String: [String: Any]] = [:]
        for (k, val) in v { if let d = val as? [String: Any] { out[k] = d } }
        return out
    }

    /// proxy-groups：名称 → proxies 列表（首项即默认指向，供解析去向）。
    nonisolated static func proxyGroups(_ yaml: String) -> [(name: String, proxies: [String])] {
        guard let v = topLevelValue(named: "proxy-groups", in: yaml) as? [Any] else { return [] }
        return v.compactMap { item in
            guard let g = item as? [String: Any], let name = text(g["name"]) else { return nil }
            let proxies = (g["proxies"] as? [Any])?.compactMap { text($0) } ?? []
            return (name, proxies)
        }
    }

    /// proxy-groups 完整定义（原始 dict：name / type / proxies / use / url / interval / tolerance）。
    nonisolated static func proxyGroupDefs(_ yaml: String) -> [[String: Any]] {
        guard let v = topLevelValue(named: "proxy-groups", in: yaml) as? [Any] else { return [] }
        return v.compactMap { $0 as? [String: Any] }
    }

    /// 取出 proxy-providers 中 type: http 的 url 列表（用于跟随抓取真实节点）。
    nonisolated static func providerURLs(_ yaml: String) -> [String] {
        guard let value = topLevelValue(named: "proxy-providers", in: yaml),
              let providers = value as? [String: Any] else { return [] }
        var urls: [String] = []
        for case let p as [String: Any] in providers.values {
            if let url = p["url"] as? String, url.hasPrefix("http") { urls.append(url) }
        }
        return urls
    }

    // MARK: - Clash proxy → sing-box outbound

    nonisolated private static func node(from raw: [String: Any], globalFP: String = "") -> ProxyNode? {
        var p = raw
        if str(p["client-fingerprint"]).isEmpty, !globalFP.isEmpty { p["client-fingerprint"] = globalFP }
        let type = str(p["type"]).lowercased()
        let name = str(p["name"])
        let server = str(p["server"])
        // hysteria / hysteria2 端口跳跃：`ports: 443,20000-30000`，可以没有 port
        let hop = type.hasPrefix("hy") ? PortHopping(str(p["ports"])) : nil
        let port = int(p["port"]) > 0 ? int(p["port"]) : (hop?.first ?? 0)
        guard !server.isEmpty, port > 0 else { return nil }

        var o: [String: Any] = ["tag": name, "server": server, "server_port": port]

        if let hop {
            o["server_ports"] = hop.ranges
            if let v = seconds(p["hop-interval"]) { o["hop_interval"] = v }
        }

        switch type {
        case "ss", "shadowsocks":
            o["type"] = "shadowsocks"
            o["method"] = str(p["cipher"])
            o["password"] = str(p["password"])
            applyPlugin(&o, p)

        case "vmess":
            o["type"] = "vmess"
            o["uuid"] = str(p["uuid"])
            o["alter_id"] = int(p["alterId"])
            o["security"] = str(p["cipher"]).isEmpty ? "auto" : str(p["cipher"])
            applyTransport(&o, p)
            if bool(p["tls"]) { o["tls"] = tls(p, defaultSNI: str(p["servername"])) }

        case "vless":
            o["type"] = "vless"
            o["uuid"] = str(p["uuid"])
            if !str(p["flow"]).isEmpty { o["flow"] = str(p["flow"]) }
            applyTransport(&o, p)
            if bool(p["tls"]) || p["reality-opts"] != nil {
                o["tls"] = tlsWithReality(p, defaultSNI: str(p["servername"]))
            }

        case "trojan":
            o["type"] = "trojan"
            o["password"] = str(p["password"])
            applyTransport(&o, p)
            o["tls"] = tlsWithReality(p, defaultSNI: str(p["sni"]))

        case "hysteria2", "hy2":
            o["type"] = "hysteria2"
            o["password"] = str(p["password"])
            var t = tls(p, defaultSNI: str(p["sni"]))
            t["enabled"] = true
            o["tls"] = t
            if let obfs = p["obfs"] as? String, !obfs.isEmpty {
                o["obfs"] = ["type": obfs, "password": str(p["obfs-password"])]
            }

        case "tuic":
            o["type"] = "tuic"
            o["uuid"] = str(p["uuid"])
            o["password"] = str(p["password"])
            if !str(p["congestion-control"]).isEmpty { o["congestion_control"] = str(p["congestion-control"]) }
            if !str(p["udp-relay-mode"]).isEmpty { o["udp_relay_mode"] = str(p["udp-relay-mode"]) }
            if bool(p["reduce-rtt"]) { o["zero_rtt_handshake"] = true }
            var t = tls(p, defaultSNI: str(p["sni"]))
            if bool(p["disable-sni"]) { t["disable_sni"] = true }
            o["tls"] = t

        case "anytls":
            o["type"] = "anytls"
            o["password"] = str(p["password"])
            o["tls"] = tlsWithReality(p, defaultSNI: str(p["sni"]))
            // 会话复用参数：Clash 为秒数（整数），sing-box 为时长字符串。
            if let v = seconds(p["idle-session-check-interval"]) { o["idle_session_check_interval"] = v }
            if let v = seconds(p["idle-session-timeout"]) { o["idle_session_timeout"] = v }
            if p["min-idle-session"] != nil { o["min_idle_session"] = int(p["min-idle-session"]) }

        case "socks5", "socks":
            o["type"] = "socks"
            o["version"] = "5"
            if !str(p["username"]).isEmpty { o["username"] = str(p["username"]) }
            if !str(p["password"]).isEmpty { o["password"] = str(p["password"]) }

        case "http", "https":
            o["type"] = "http"
            if !str(p["username"]).isEmpty { o["username"] = str(p["username"]) }
            if !str(p["password"]).isEmpty { o["password"] = str(p["password"]) }
            if bool(p["tls"]) || type == "https" { o["tls"] = tls(p, defaultSNI: str(p["sni"])) }

        case "ssh":
            o["type"] = "ssh"
            if !str(p["username"]).isEmpty { o["user"] = str(p["username"]) }
            if !str(p["password"]).isEmpty { o["password"] = str(p["password"]) }
            if !str(p["private-key"]).isEmpty { o["private_key"] = str(p["private-key"]) }
            if let hostKey = p["host-key"] as? [Any], !hostKey.isEmpty { o["host_key"] = hostKey.map { str($0) } }

        case "hysteria":
            o["type"] = "hysteria"
            // 鉴权：auth-str（明文）或 auth_str；Clash 用 auth-str
            if !str(p["auth-str"]).isEmpty { o["auth_str"] = str(p["auth-str"]) }
            else if !str(p["auth_str"]).isEmpty { o["auth_str"] = str(p["auth_str"]) }
            // 带宽（sing-box hysteria 需要；Clash 形如 "100 Mbps" 或纯数字）
            let up = hysteriaMbps(p["up"]), down = hysteriaMbps(p["down"])
            if up > 0 { o["up_mbps"] = up }
            if down > 0 { o["down_mbps"] = down }
            if !str(p["obfs"]).isEmpty { o["obfs"] = str(p["obfs"]) }
            var t = tls(p, defaultSNI: str(p["sni"]))
            t["enabled"] = true
            o["tls"] = t

        default:
            return nil // 暂不支持的协议（mieru / ssr / wireguard 等 sing-box 无对应出站）
        }

        // 链式代理：dialer-proxy（前置节点/组名）→ sing-box detour。此处先存原始名，
        // 组装配置时（ProxyTopology.mapDetours / sanitizeDetours）再映射成唯一化后的 tag，目标不存在/成环则丢弃。
        let dialer = str(p["dialer-proxy"])
        if !dialer.isEmpty, dialer != name { o["detour"] = dialer }

        return ProxyNode.make(name: name, type: o["type"] as? String ?? type, server: server, port: port, outbound: o)
    }

    /// SIP003 插件。内核没有的插件（shadow-tls、restls 等）原样写进去：由启动前校验换成占位并告知用户，
    /// 比当成没有插件、得到一个必然超时的节点好；也不能删节点，否则以它为前置的节点会悄悄直连。
    nonisolated private static func applyPlugin(_ o: inout [String: Any], _ p: [String: Any]) {
        let plugin = str(p["plugin"])
        guard !plugin.isEmpty else { return }
        let opts = p["plugin-opts"] as? [String: Any] ?? [:]
        // SIP003 选项值里的 \ ; = 需要转义
        func esc(_ v: Any?) -> String {
            str(v).replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: ";", with: "\\;").replacingOccurrences(of: "=", with: "\\=")
        }
        var parts: [String] = []
        switch plugin.lowercased() {
        case "obfs", "obfs-local", "simple-obfs":
            o["plugin"] = "obfs-local"
            parts = ["obfs=" + (str(opts["mode"]).isEmpty ? "http" : esc(opts["mode"]))]
            if !str(opts["host"]).isEmpty { parts.append("obfs-host=" + esc(opts["host"])) }
        case "v2ray-plugin":
            o["plugin"] = "v2ray-plugin"
            parts = ["mode=" + (str(opts["mode"]).isEmpty ? "websocket" : esc(opts["mode"]))]
            if bool(opts["tls"]) { parts.append("tls") }
            if !str(opts["host"]).isEmpty { parts.append("host=" + esc(opts["host"])) }
            if !str(opts["path"]).isEmpty { parts.append("path=" + esc(opts["path"])) }
        default:
            o["plugin"] = plugin
        }
        if !parts.isEmpty { o["plugin_opts"] = parts.joined(separator: ";") }
    }

    nonisolated private static func applyTransport(_ o: inout [String: Any], _ p: [String: Any]) {
        let network = str(p["network"]).lowercased()
        switch network {
        case "ws", "httpupgrade":
            let upgrade = network == "httpupgrade" || bool((p["ws-opts"] as? [String: Any])?["v2ray-http-upgrade"])
            var t: [String: Any] = ["type": upgrade ? "httpupgrade" : "ws"]
            if let ws = p["ws-opts"] as? [String: Any] {
                if let path = ws["path"] as? String, !path.isEmpty { t["path"] = path }
                if let headers = ws["headers"] as? [String: Any], let host = headers["Host"] ?? headers["host"] {
                    if upgrade { t["host"] = str(host) } else { t["headers"] = ["Host": str(host)] }
                }
            }
            o["transport"] = t
        case "grpc":
            let svc = (p["grpc-opts"] as? [String: Any]).map { str($0["grpc-service-name"]) } ?? ""
            o["transport"] = ["type": "grpc", "service_name": svc]
        case "h2", "http":
            var t: [String: Any] = ["type": "http"]
            if let h2 = p["h2-opts"] as? [String: Any] {
                if let path = h2["path"] as? String, !path.isEmpty { t["path"] = path }
                if let host = h2["host"] as? [Any] { t["host"] = host.map { str($0) } }
            }
            o["transport"] = t
        case "", "tcp", "raw", "none":
            break // 无 transport
        default:
            // 内核没有的传输方式（xhttp、kcp 等）：原样写进去由启动前校验换成占位，别冒充 TCP（见 applyPlugin）
            o["transport"] = ["type": network]
        }
    }

    nonisolated private static func tls(_ p: [String: Any], defaultSNI: String) -> [String: Any] {
        var t: [String: Any] = ["enabled": true]
        let sni = !str(p["servername"]).isEmpty ? str(p["servername"])
            : (!str(p["sni"]).isEmpty ? str(p["sni"]) : defaultSNI)
        if !sni.isEmpty { t["server_name"] = sni }
        if bool(p["skip-cert-verify"]) { t["insecure"] = true }
        if let alpn = p["alpn"] as? [Any], !alpn.isEmpty { t["alpn"] = alpn.map { str($0) } }
        let fp = str(p["client-fingerprint"])
        if !fp.isEmpty { t["utls"] = ["enabled": true, "fingerprint": fp] }
        return t
    }

    /// tls + 可选 reality-opts（vless / trojan / anytls 共用）；reality 缺指纹由 `UTLS.sanitize` 补默认。
    nonisolated private static func tlsWithReality(_ p: [String: Any], defaultSNI: String) -> [String: Any] {
        var t = tls(p, defaultSNI: defaultSNI)
        if let r = p["reality-opts"] as? [String: Any] {
            t["reality"] = ["enabled": true,
                            "public_key": str(r["public-key"]),
                            "short_id": str(r["short-id"])]
        }
        return t
    }

    /// Clash 秒数（整数或 "30"/"30s"）→ sing-box 时长字符串；无效返回 nil。
    nonisolated private static func seconds(_ v: Any?) -> String? {
        let s = str(v).trimmingCharacters(in: .whitespaces)
        if let n = Int(s), n > 0 { return "\(n)s" }
        if s.count > 1, s.last.map({ "smh".contains($0) }) == true, Int(s.dropLast()).map({ $0 > 0 }) == true { return s }
        return nil
    }

    // MARK: - 取值工具

    nonisolated private static func str(_ v: Any?) -> String { text(v) ?? "" }

    /// 标量转字符串（纯数字的节点名会被解析成 Int）；不是标量 → nil。
    nonisolated static func text(_ v: Any?) -> String? {
        if let s = v as? String { return s }
        if let b = v as? Bool { return b ? "true" : "false" }
        if let i = v as? Int { return String(i) }
        return nil
    }

    nonisolated private static func int(_ v: Any?) -> Int {
        if let i = v as? Int { return i }
        if let s = v as? String { return Int(s) ?? 0 }
        return 0
    }

    nonisolated private static func bool(_ v: Any?) -> Bool {
        if let b = v as? Bool { return b }
        if let s = v as? String { return s == "true" || s == "1" }
        return false
    }

    /// hysteria 带宽：Clash 可能写成 "100 Mbps" / "100" / 数字，取前导数字当 Mbps。
    nonisolated private static func hysteriaMbps(_ v: Any?) -> Int {
        if let i = v as? Int { return i }
        guard let s = v as? String else { return 0 }
        let num = s.prefix { $0.isNumber }
        return Int(num) ?? 0
    }

    // MARK: - 迷你 YAML 解析

    /// 已见过的锚点（`&名字`）→ 值，供 `*名字` 与 `<<` 合并引用。
    private typealias Anchors = [String: Any]

    /// 取顶层键的值（list / map / scalar）。
    nonisolated static func topLevelValue(named key: String, in yaml: String) -> Any? {
        let lines = tokenize(yaml)
        var anchors: Anchors = [:]
        // 用到锚点的文件：目标键之前的内容也要解析一遍，把锚点收集起来（锚点必须先定义后引用）
        let collect = yaml.contains(": *") || yaml.contains("- *") || yaml.contains("[*")
        var i = 0
        /// 子块的后续行：更深缩进，或与键同缩进的列表项（已经在列表里时，横线后漏了空格也认）。
        func continues(_ line: Token, _ block: [Token]) -> Bool {
            line.indent > 0 || isItem(line.text) || ((block.first.map { $0.indent == 0 } ?? true) && isSloppyItem(line.text))
        }
        while i < lines.count {
            guard lines[i].indent == 0, !isItem(lines[i].text), let colon = keyColon(lines[i].text) else { i += 1; continue }
            let name = unquote(String(lines[i].text[..<colon]))
            guard name == key || collect else { i += 1; continue }
            let value = String(lines[i].text[lines[i].text.index(after: colon)...])
            i += 1
            // 后续更深缩进的行是子块；列表项允许与键同缩进（PyYAML 的默认输出）
            var block: [Token] = []
            while i < lines.count, continues(lines[i], block) { block.append(lines[i]); i += 1 }
            var cursor = 0
            let parsed = parseValue(value, block, &cursor, parent: -1, &anchors)
            if name == key { return (parsed as? String)?.isEmpty == true ? nil : parsed }
        }
        return nil
    }

    private struct Token { let indent: Int; let text: String }

    /// 列表项：`-` 后必须是空格或行尾（`---` 是文档分隔符，不是列表项）。
    nonisolated private static func isItem(_ text: String) -> Bool {
        var it = text.utf8.makeIterator()
        guard it.next() == UInt8(ascii: "-") else { return false }
        let next = it.next()
        return next == nil || next == UInt8(ascii: " ") || next == UInt8(ascii: "\t")
    }

    /// 横线后漏了空格的列表项（`-{name: a}`）：不合规范，但只写坏一行不该丢掉后面整个列表。
    nonisolated private static func isSloppyItem(_ text: String) -> Bool { text.hasPrefix("-") && !text.hasPrefix("---") }

    /// 第一项就漏了空格的列表。横线开头的键（`-x: {...}`）是合法的映射，要排除。
    nonisolated private static func startsSloppyList(_ tokens: [Token], _ i: Int) -> Bool {
        let text = tokens[i].text
        guard isSloppyItem(text) else { return false }
        if text.hasPrefix("-{") || text.hasPrefix("-[") { return true }
        guard i + 1 < tokens.count else { return false }
        let next = tokens[i + 1]
        guard let colon = keyColon(text) else { return next.indent == tokens[i].indent && isSloppyItem(next.text) }
        return text.index(after: colon) < text.endIndex && next.indent > tokens[i].indent   // `-name: a` 后面还有更深的键
    }

    /// 没加引号却带 ` #` 的名字。按「# 之前 / 之后」建索引：几百个名字乘几千行，逐个查找太慢。
    private struct HashNames {
        private(set) var all: Set<String> = []
        private var tails: [String: Set<String>] = [:]
        private var headLengths: Set<Int> = [], tailLengths: Set<Int> = []

        nonisolated init() {}

        nonisolated mutating func insert(_ name: String) {
            guard name.contains(" #"), all.insert(name).inserted else { return }
            for i in name.indices where name[i] == "#" {
                let head = String(name[..<i]), tail = String(name[i...])
                tails[head, default: []].insert(tail)
                headLengths.insert(head.count)
                tailLengths.insert(tail.count)
            }
        }

        /// line 里 i 处的 # 是否属于某个名字。
        nonisolated func covers(_ line: String, _ i: String.Index) -> Bool {
            headLengths.contains { h in
                guard let from = line.index(i, offsetBy: -h, limitedBy: line.startIndex),
                      let ends = tails[String(line[from..<i])] else { return false }
                return tailLengths.contains { t in
                    line.index(i, offsetBy: t, limitedBy: line.endIndex).map { ends.contains(String(line[i..<$0])) } ?? false
                }
            }
        }
    }

    /// 逐字扫描时的引号 / 括号状态，可跨行延续。引号只在标量开头才算开引号，`Bob's` 里的撇号不算。
    private struct Scanner {
        var depth = 0
        var quote: Character?
        private(set) var escaped = false // 双引号内、刚读到反斜杠
        private var atStart = true       // 当前位置是标量开头
        private var prev: Character = " "
        private var closedQuote = false  // 前一个字符是闭引号

        nonisolated init() {}

        /// 吃进一个字符，返回它是否在引号外。
        nonisolated mutating func feed(_ ch: Character) -> Bool {
            defer { prev = ch }
            if let q = quote {
                closedQuote = false
                if escaped { escaped = false }
                else if ch == "\\", q == "\"" { escaped = true }
                else if ch == q { quote = nil; closedQuote = true }
                return false
            }
            if closedQuote, ch == "'", prev == "'" {   // '' 是单引号串里的转义，继续留在串内
                quote = "'"; closedQuote = false
                return false
            }
            let afterQuote = closedQuote
            closedQuote = false
            switch ch {
            case " ", "\t":
                if prev == ":" { atStart = true }
                closedQuote = afterQuote
            case "\"", "'":
                let opens = atStart
                atStart = false
                if opens { quote = ch; return false }
            case "{", "[": depth += 1; atStart = true
            case "}", "]": depth -= 1; atStart = false
            case ",": atStart = depth > 0
            case ":": atStart = afterQuote       // {"a":"b"}：冒号后可以没有空格
            case "-": break                      // 列表项的横线不改变「标量开头」
            default: atStart = false
            }
            return true
        }

        /// 扫描一行；遇到注释（引号外、前面是空白的 #）即停，返回正文。落在 names 里某个名字中间的 # 不算注释。
        nonisolated mutating func body(of line: String, names: HashNames = HashNames()) -> String {
            feedAll(line, stopAtComment: true, names: names)
                .map { String(line[..<$0]).trimmingCharacters(in: .whitespaces) } ?? line
        }

        /// 折行：换行折成一个空格；双引号串行尾的反斜杠表示直接相连。返回接在正文后的连接方式。
        nonisolated mutating func newline(_ body: inout String) {
            if quote != nil, escaped { escaped = false; body.removeLast(); return }
            _ = feed(" ")
            body.append(" ")
        }

        @discardableResult
        nonisolated mutating func feedAll(_ line: String, stopAtComment: Bool = false,
                                          names: HashNames = HashNames()) -> String.Index? {
            var idx = line.startIndex
            while idx < line.endIndex {
                let ch = line[idx]
                if stopAtComment, ch == "#", quote == nil, idx == line.startIndex || prev == " " || prev == "\t",
                   !names.covers(line, idx) { return idx }
                _ = feed(ch)
                idx = line.index(after: idx)
            }
            return nil
        }
    }

    nonisolated private static func tokenize(_ yaml: String) -> [Token] {
        var text = yaml
        if text.utf8.contains(UInt8(ascii: "\r")) {
            text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        }
        if text.unicodeScalars.first == "\u{FEFF}" { text.unicodeScalars.removeFirst() }
        text.makeContiguousUTF8()
        var raw: [Token] = []
        // 按字节处理：按字符切分十几万行的文件明显更慢
        let space = UInt8(ascii: " "), tab = UInt8(ascii: "\t")
        for line in text.utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false) {
            // 行首的制表符视作两个空格
            var indent = 0, start = line.startIndex, end = line.endIndex
            while start < end, line[start] == space || line[start] == tab {
                indent += line[start] == tab ? 2 : 1
                start = line.index(after: start)
            }
            while end > start, case let last = line.index(before: end), line[last] == space || line[last] == tab { end = last }
            raw.append(Token(indent: indent, text: String(Substring(line[start..<end]))))   // 空行留给块标量判断
        }
        var names = HashNames()
        let out = tokens(raw, names: &names)
        // 有的文件名字带 ` #` 却没加引号（`{name: HK #1, …}`）。既然节点保留了全名，分组和规则里的同名引用也要保留。
        guard !names.all.isEmpty else { return out }
        return tokens(raw, names: &names)
    }

    /// 去掉注释，把折行的流式集合、引号串、普通标量并回一行。names：不加引号却带 ` #` 的节点名，边扫边收集。
    nonisolated private static func tokens(_ raw: [Token], names: inout HashNames) -> [Token] {
        let known = names
        var out: [Token] = []
        out.reserveCapacity(raw.count)
        var i = 0
        var joinBarrier = 0   // 上次并行失败扫到的位置：在它之前不再尝试，免得坏文件反复扫到底
        while i < raw.count {
            let line = raw[i]
            i += 1
            let bytes = line.text.utf8
            if bytes.isEmpty || bytes.first == UInt8(ascii: "#") { continue }
            if let (head, style) = blockScalarHeader(line.text) {
                let column = valueParentColumn(line)
                var content: [Token] = []
                while i < raw.count, raw[i].text.isEmpty || raw[i].indent > column { content.append(raw[i]); i += 1 }
                out.append(Token(indent: line.indent, text: head + quoted(blockScalar(content, style))))
                continue
            }
            let flow = startsFlow(line.text)
            var body = line.text
            var hadComment = false
            if flow || bytes.contains(where: { $0 == UInt8(ascii: "#") || $0 == UInt8(ascii: "\"") || $0 == UInt8(ascii: "'") }) {
                var scanner = Scanner()
                body = scanner.body(of: line.text, names: known)
                hadComment = body.utf8.count < line.text.utf8.count
                if (flow && scanner.depth > 0) || scanner.quote != nil {
                    // 去掉「注释」后括号反而不配对 → 那是没加引号的名字，保留整行
                    var whole = Scanner()
                    whole.feedAll(line.text)
                    if flow, whole.depth == 0, whole.quote == nil {
                        body = line.text
                        var item = String(itemContent(line).text)
                        if !item.hasPrefix("{"), !item.hasPrefix("["), let colon = keyColon(item) {
                            item = item[item.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                        }
                        let value = parseFlow(item, [:], depth: 0)
                        let map = value as? [String: Any]
                        if let name = map?["name"] as? String { names.insert(name) }
                        for case let member as String in (value as? [Any]) ?? (map?["proxies"] as? [Any]) ?? [] { names.insert(member) }
                    } else if i > joinBarrier {
                        let column = valueParentColumn(line)
                        var end = i
                        if let joined = join(body, scanner, raw, &end, deeperThan: column) {
                            out.append(Token(indent: line.indent, text: joined))
                            i = end
                            continue
                        }
                        joinBarrier = end
                    }
                }
            }
            if body.isEmpty { continue }
            // 普通标量折行（PyYAML 默认 80 列）：后面更深缩进、又不像键或列表项的行是它的后半截
            if !flow, !hadComment, i < raw.count, raw[i].indent > line.indent, foldable(body) {
                let column = valueParentColumn(line)
                let hasKey = keyColon(body) != nil
                // 名字折行后可能以 `- ` 开头（`香港` / `- 01`）；但 `- DOMAIN,…` 是缩进写歪的下一条规则
                while i < raw.count, raw[i].indent > column, !raw[i].text.isEmpty, !raw[i].text.hasPrefix("#"),
                      keyColon(raw[i].text) == nil, hasKey || !looksLikeRule(raw[i].text) {
                    body += " " + raw[i].text
                    i += 1
                }
            }
            out.append(Token(indent: line.indent, text: body))
        }
        return out
    }

    /// 以 `|` / `>` 结尾、内容在后续行的块标量：返回 `键: ` 部分与样式。
    nonisolated private static func blockScalarHeader(_ text: String) -> (head: String, style: Substring)? {
        guard text.utf8.contains(where: { $0 == UInt8(ascii: "|") || $0 == UInt8(ascii: ">") }) else { return nil }
        var line = Substring(text)
        if let comment = text.range(of: " #") { line = line[..<comment.lowerBound] }
        while line.last == " " || line.last == "\t" { line.removeLast() }
        let style = line.lastIndex { " \t".contains($0) }.map { line[line.index(after: $0)...] } ?? line
        guard let mark = style.first, mark == "|" || mark == ">", style.count <= 3,
              style.dropFirst().allSatisfy({ "+-123456789".contains($0) }) else { return nil }
        let head = line.dropLast(style.count)
        var before = head.trimmingCharacters(in: .whitespaces)
        if let space = before.lastIndex(of: " "), before[before.index(after: space)...].hasPrefix("&") {   // 锚点
            before = before[..<space].trimmingCharacters(in: .whitespaces)
        }
        // 前面必须是键或横线；`name: HK |` 这种只是名字里的竖线
        return before.hasSuffix(":") || before == "-" ? (String(head), style) : nil
    }

    /// 块标量内容：`|` 保留换行，`>` 折成空格。`>` 不留结尾换行（正则、规则里多一个换行只会坏事）。
    nonisolated private static func blockScalar(_ lines: [Token], _ style: Substring) -> String {
        guard let base = lines.first(where: { !$0.text.isEmpty })?.indent else { return "" }
        var lines = lines
        while lines.last?.text.isEmpty == true { lines.removeLast() }
        guard style.first == "|" else {
            var out = ""
            for l in lines { out += l.text.isEmpty ? "\n" : (out.isEmpty || out.hasSuffix("\n") ? "" : " ") + l.text }
            return out
        }
        let text = lines.map { String(repeating: " ", count: $0.text.isEmpty ? 0 : max(0, $0.indent - base)) + $0.text }.joined(separator: "\n")
        return style.contains("-") ? text : text + "\n"
    }

    nonisolated private static func quoted(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n") + "\""
    }

    /// 去掉开头的 `- `，返回剩余内容与它所在的列。
    nonisolated private static func itemContent(_ line: Token) -> (column: Int, text: Substring) {
        var column = line.indent, rest = Substring(line.text)
        while rest.hasPrefix("- ") {
            let next = rest.dropFirst().drop { $0 == " " }
            column += rest.count - next.count
            rest = next
        }
        return (column, rest)
    }

    /// 该行的值所属的键（或横线）所在列：值的后半截必须比它更深缩进。
    nonisolated private static func valueParentColumn(_ line: Token) -> Int {
        let (column, rest) = itemContent(line)
        return keyColon(String(rest)) == nil ? line.indent : column
    }

    /// `- 大写类型,…`：规则行。
    nonisolated private static func looksLikeRule(_ text: String) -> Bool {
        guard isItem(text), let comma = text.firstIndex(of: ",") else { return false }
        let type = text[..<comma].dropFirst(2)
        return !type.isEmpty && type.allSatisfy { $0.isASCII && ($0.isUppercase || $0 == "-") }
    }

    /// 行内值是没加引号的普通标量，可能折行到下一行。
    nonisolated private static func foldable(_ text: String) -> Bool {
        var value = itemContent(Token(indent: 0, text: text)).text
        if let colon = keyColon(String(value)) {
            let s = String(value)
            value = Substring(s[s.index(after: colon)...].trimmingCharacters(in: .whitespaces))
        }
        guard let c = value.first else { return false }
        return !"\"'&*|>{[".contains(c) && value != "-"
    }

    /// 该行的值是否以流式集合 `{` / `[` 开头（可带锚点）。
    nonisolated private static func startsFlow(_ text: String) -> Bool {
        guard text.utf8.contains(where: { $0 == UInt8(ascii: "{") || $0 == UInt8(ascii: "[") }) else { return false }
        var rest = Substring(text)
        while rest.hasPrefix("- ") { rest = rest.dropFirst(2).drop { $0 == " " } }
        if !rest.hasPrefix("{"), !rest.hasPrefix("["), let colon = keyColon(String(rest)) {
            let value = String(rest)
            rest = Substring(String(value[value.index(after: colon)...]).trimmingCharacters(in: .whitespaces))
        }
        if rest.hasPrefix("&"), let space = rest.firstIndex(of: " ") { rest = rest[space...].drop { $0 == " " } }
        return rest.hasPrefix("{") || rest.hasPrefix("[")
    }

    /// 把跨行的流式集合 / 引号串并成一行，i 前进到用掉的行之后。
    /// 遇到新的列表项、顶层键，或引号没闭合却退回了缩进，说明这行本来就写坏了 → nil，只坏它自己、不吞后面的内容。
    nonisolated private static func join(_ first: String, _ start: Scanner, _ raw: [Token], _ i: inout Int, deeperThan column: Int) -> String? {
        var scanner = start, body = first
        while i < raw.count {
            let line = raw[i]
            if line.text.isEmpty { i += 1; continue }
            if scanner.quote != nil {
                if line.indent <= column { return nil }
            } else {
                if isItem(line.text), line.indent <= column { return nil }
                if line.indent == 0, let c = line.text.first, !"{}[],\"'#".contains(c) { return nil }
            }
            scanner.newline(&body)
            body += scanner.body(of: line.text)
            i += 1
            if scanner.depth <= 0, scanner.quote == nil { return body }
        }
        return nil
    }

    /// 解析冒号 / 横线后面的值：行内值，或后续的子块。parent = 键所在缩进。
    nonisolated private static func parseValue(_ raw: String, _ tokens: [Token], _ i: inout Int, parent: Int,
                                               _ anchors: inout Anchors) -> Any {
        var text = raw.trimmingCharacters(in: .whitespaces)
        var anchor: String?
        if text.hasPrefix("&") {
            let name = text.dropFirst().prefix { $0 != " " }
            anchor = String(name)
            text = String(text.dropFirst(name.count + 1)).trimmingCharacters(in: .whitespaces)
        }
        let value: Any
        if !text.isEmpty {
            value = inlineValue(text, anchors)
        } else if i < tokens.count, tokens[i].indent > parent || (tokens[i].indent == parent && isItem(tokens[i].text)) {
            value = parseBlock(tokens, &i, indent: tokens[i].indent, &anchors)
        } else {
            value = ""
        }
        if let anchor { anchors[anchor] = value }
        return value
    }

    nonisolated private static func inlineValue(_ text: String, _ anchors: Anchors, depth: Int = 0) -> Any {
        if text.hasPrefix("*"), let v = anchors[String(text.dropFirst())] { return v }
        return text.hasPrefix("{") || text.hasPrefix("[") ? parseFlow(text, anchors, depth: depth) : scalar(text)
    }

    /// `<<: *a` / `<<: [*a, *b]`：并入引用的映射，自己写了的键优先。
    nonisolated private static func merged(_ map: [String: Any]) -> [String: Any] {
        guard let source = map["<<"] else { return map }
        var out = map
        out["<<"] = nil
        for case let m as [String: Any] in (source as? [Any]) ?? [source] { out.merge(m) { own, _ in own } }
        return out
    }

    /// 递归解析一段同层 token：返回 [Any]（列表）或 [String:Any]（映射）。
    nonisolated private static func parseBlock(_ tokens: [Token], _ i: inout Int, indent: Int, _ anchors: inout Anchors) -> Any {
        if i < tokens.count, isItem(tokens[i].text) || startsSloppyList(tokens, i) {
            return parseList(tokens, &i, indent: indent, &anchors)
        }
        // 值整个写在键的下一行：流式集合或单个标量
        if i < tokens.count, tokens[i].text.hasPrefix("{") || tokens[i].text.hasPrefix("[") || keyColon(tokens[i].text) == nil {
            i += 1
            return inlineValue(tokens[i - 1].text, anchors)
        }
        return parseMap(tokens, &i, indent: indent, &anchors)
    }

    nonisolated private static func parseList(_ tokens: [Token], _ i: inout Int, indent: Int, _ anchors: inout Anchors) -> [Any] {
        var arr: [Any] = []
        while i < tokens.count, tokens[i].indent == indent, isSloppyItem(tokens[i].text) {
            let rest = tokens[i].text.dropFirst()
            let after = rest.trimmingCharacters(in: .whitespaces)
            i += 1
            if !after.hasPrefix("{"), !after.hasPrefix("["), !after.hasPrefix("&"), let colon = keyColon(after) {
                // "- key: value" → 以该行为首的映射，合并后续更深缩进行
                var sub: [Token] = []
                while i < tokens.count, tokens[i].indent > indent { sub.append(tokens[i]); i += 1 }
                // 子键的缩进：首键有值时，下一个像键的行就是它的兄弟键，以那行为准（横线后可能是制表符）；否则按首键所在列算
                let column = indent + 1 + rest.prefix { $0 == " " || $0 == "\t" }.count
                let firstHasValue = after.index(after: colon) < after.endIndex
                let child = firstHasValue ? (sub.first { keyColon($0.text) != nil }?.indent ?? column) : column
                sub.insert(Token(indent: child, text: after), at: 0)
                var c = 0
                arr.append(parseMap(sub, &c, indent: child, &anchors))
            } else {
                arr.append(parseValue(after, tokens, &i, parent: indent, &anchors, inList: true))
            }
            while i < tokens.count, tokens[i].indent > indent { i += 1 }   // 折行的标量等不认识的内容：只跳过它自己
        }
        return arr
    }

    /// 列表项的子块必须更深缩进：同缩进的 `- ` 是下一项。
    nonisolated private static func parseValue(_ raw: String, _ tokens: [Token], _ i: inout Int, parent: Int,
                                               _ anchors: inout Anchors, inList: Bool) -> Any {
        if inList, i < tokens.count, tokens[i].indent == parent {
            var end = 0
            return parseValue(raw, [], &end, parent: parent, &anchors)
        }
        return parseValue(raw, tokens, &i, parent: parent, &anchors)
    }

    nonisolated private static func parseMap(_ tokens: [Token], _ i: inout Int, indent: Int, _ anchors: inout Anchors) -> [String: Any] {
        var map: [String: Any] = [:]
        while i < tokens.count, tokens[i].indent == indent, !isItem(tokens[i].text) {
            let text = tokens[i].text
            i += 1
            if let colon = keyColon(text) {
                let key = unquote(String(text[..<colon]))
                map[key] = parseValue(String(text[text.index(after: colon)...]), tokens, &i, parent: indent, &anchors)
            }
            while i < tokens.count, tokens[i].indent > indent { i += 1 }   // 同上
        }
        return merged(map)
    }

    /// 找到作为 "key:" 分隔的冒号位置（跳过引号内/值内的冒号）。
    nonisolated private static func keyColon(_ s: String) -> String.Index? {
        if let quote = s.first, quote == "\"" || quote == "'" {
            var scanner = Scanner()
            var idx = s.startIndex
            while idx < s.endIndex {
                let outside = scanner.feed(s[idx])
                if outside { return s[idx] == ":" ? idx : nil }
                idx = s.index(after: idx)
            }
            return nil
        }
        // 第一个 ": " 或行尾 ":"
        let bytes = s.utf8
        var idx = bytes.startIndex
        while let colon = bytes[idx...].firstIndex(of: UInt8(ascii: ":")) {
            let next = bytes.index(after: colon)
            if next == bytes.endIndex || bytes[next] == UInt8(ascii: " ") || bytes[next] == UInt8(ascii: "\t") { return colon }
            idx = next
        }
        return nil
    }

    /// 解析内联流式 {a: b, c: d} 或 [x, y]
    nonisolated private static func parseFlow(_ s: String, _ anchors: Anchors, depth: Int) -> Any {
        guard depth < 32 else { return "" }   // 恶意内容的超深嵌套会爆栈
        let t = s.trimmingCharacters(in: .whitespaces)
        let parts = splitTopLevel(String(t.dropFirst().dropLast())).map { $0.trimmingCharacters(in: .whitespaces) }
        if t.hasPrefix("[") {
            return parts.map { inlineValue($0, anchors, depth: depth + 1) }
        }
        var map: [String: Any] = [:]
        for p in parts {
            guard let colon = keyColon(p) else { continue }
            let v = String(p[p.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            map[unquote(String(p[..<colon]))] = inlineValue(v, anchors, depth: depth + 1)
        }
        return merged(map)
    }

    /// 按顶层逗号切分（忽略嵌套 {} [] 与引号内的逗号）。
    nonisolated private static func splitTopLevel(_ s: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var scanner = Scanner()
        _ = scanner.feed("{")   // 处在流式集合内：逗号之后又是标量开头
        for ch in s {
            if scanner.feed(ch), ch == ",", scanner.depth == 1 {
                parts.append(current); current = ""
            } else {
                current.append(ch)
            }
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty { parts.append(current) }
        return parts
    }

    /// 标量：去引号、识别 bool / int。
    nonisolated private static func scalar(_ s: String) -> Any {
        let v = unquote(s)
        if s.hasPrefix("\"") || s.hasPrefix("'") { return v } // 显式字符串
        switch v.lowercased() {
        case "true": return true
        case "false": return false
        case "null", "~": return ""
        default: break
        }
        // 只有能原样还原的才当整数：`short-id: 01234567`、`password: 007` 转成 Int 会丢掉前导零
        if let i = Int(v), String(i) == v { return i }
        return v
    }

    nonisolated private static func unquote(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard t.count >= 2, let q = t.first, q == t.last, q == "\"" || q == "'" else { return t }
        let inner = String(t.dropFirst().dropLast())
        if q == "'" { return inner.replacingOccurrences(of: "''", with: "'") }
        return inner.contains("\\") ? unescape(inner) : inner
    }

    /// 双引号串的转义。不认识的（多为正则里没双写的 `\d` `\b`）原样保留。
    nonisolated private static func unescape(_ s: String) -> String {
        var units: [UInt16] = []
        let src = Array(s.utf16)
        func hex(_ from: Int, _ n: Int) -> UInt32? {
            guard from + n <= src.count else { return nil }
            return UInt32(String(decoding: src[from..<from + n], as: UTF16.self), radix: 16)
        }
        var i = 0
        while i < src.count {
            guard src[i] == 0x5C, i + 1 < src.count else { units.append(src[i]); i += 1; continue }
            let c = src[i + 1]
            i += 2
            switch c {
            case 0x5C, 0x22, 0x2F, 0x20: units.append(c)    // \\ \" \/ 与「反斜杠 + 空格」
            case 0x6E: units.append(0x0A)                   // \n
            case 0x74: units.append(0x09)                   // \t
            case 0x78, 0x75, 0x55:                          // \xNN \uNNNN \UNNNNNNNN（\u 代理对按 UTF-16 自然拼合）
                let n = c == 0x78 ? 2 : (c == 0x75 ? 4 : 8)
                if let v = hex(i, n), n < 8 || Unicode.Scalar(v) != nil {
                    if v > 0xFFFF, let u = Unicode.Scalar(v) { units += Array(String(Character(u)).utf16) } else { units.append(UInt16(v)) }
                    i += n
                } else {
                    units += [0x5C, c]
                }
            default: units += [0x5C, c]
            }
        }
        return String(decoding: units, as: UTF16.self)
    }
}

/// hysteria 端口跳跃写法 `443,20000-30000` → sing-box `server_ports`（`["443:443", "20000:30000"]`）。
struct PortHopping {
    let first: Int
    let ranges: [String]

    /// 只有单个端口或写法无效 → nil。
    nonisolated init?(_ text: String) {
        var ranges: [String] = [], first: Int?
        let items = text.split(whereSeparator: { $0 == "," || $0 == "/" })
        for item in items {
            let ends = item.split(whereSeparator: { $0 == "-" || $0 == ":" }).map { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard ends.count == 1 || ends.count == 2, let lo = ends[0], let hi = ends[ends.count - 1],
                  (1...65535).contains(lo), (lo...65535).contains(hi) else { return nil }
            ranges.append("\(lo):\(hi)")
            first = first ?? lo
        }
        guard let first, ranges.count > 1 || !ranges[0].hasSuffix(":\(first)") else { return nil }
        self.first = first
        self.ranges = ranges
    }
}
