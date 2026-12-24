import Foundation

/// 一个代理节点：展示字段 + 已转换好的 sing-box 出站对象（JSON 字符串）。
/// outboundJSON 中的 tag 在生成运行配置时会被统一覆盖，保证唯一。
struct ProxyNode: Codable, Identifiable, Equatable {
    var id = UUID()            // 视图身份（ForEach diff）；每次解析新生成，不可用于内容匹配
    var name: String
    var type: String      // shadowsocks / vmess / vless / trojan
    var server: String
    var port: Int
    var outboundJSON: String

    nonisolated var label: String { name.isEmpty ? "\(server):\(port)" : name }

    /// 内容相等：以 outboundJSON 为准（其中含 tag=name + 完整出站配置，是节点的稳定指纹）。
    /// 不比较随机 id —— 订阅刷新会重新解析、id 全变，按 id 判等会让选中态/归属判断在刷新后失配。
    static func == (lhs: ProxyNode, rhs: ProxyNode) -> Bool {
        lhs.outboundJSON == rhs.outboundJSON
    }

    /// 由 sing-box 出站字典构造节点（序列化为稳定 JSON 字符串）。
    nonisolated static func make(name: String, type: String, server: String, port: Int, outbound: [String: Any]) -> ProxyNode? {
        var outbound = outbound
        NodeRepair.apply(&outbound)
        // 端口越界的节点也留下：由启动前校验换成占位。丢掉它会让以它为前置的节点悄悄直连
        guard !server.isEmpty, port > 0,
              let data = try? JSONSerialization.data(withJSONObject: outbound, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return nil }
        let display = name.isEmpty ? "\(server):\(port)" : name
        return ProxyNode(name: display, type: type, server: server, port: port, outboundJSON: json)
    }

    /// 解码出站配置供组装用。再过一遍修正，让旧版本存下的节点不必等订阅刷新也能受益。
    nonisolated var outbound: [String: Any]? {
        guard let data = outboundJSON.data(using: .utf8),
              var ob = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        NodeRepair.apply(&ob)
        return ob
    }
}

/// 把各家客户端通行、但 sing-box 不认的写法改成等价写法。sing-box 遇到一个不认识的值就拒绝整份配置，
/// 一个节点会拖垮全部。这里**只做含义不变的改写**，不维护「支持列表」（换内核就过时）；
/// 改写不了的坏节点由启动前的 `sing-box check` 找出并换成占位（见 KernelRunner.checkedConfig）。
enum NodeRepair {
    nonisolated static func apply(_ o: inout [String: Any]) {
        switch (o["type"] as? String)?.lowercased() {
        case "shadowsocks":
            if let m = (o["method"] as? String)?.lowercased() {
                // 同一算法的两种叫法，sing-box 只认带 ietf 的
                let alias = ["chacha20-poly1305": "chacha20-ietf-poly1305", "xchacha20-poly1305": "xchacha20-ietf-poly1305"]
                o["method"] = alias[m] ?? m
            }
        case "vmess":
            if let s = o["security"] as? String { o["security"] = s.lowercased() }
        case "vless":
            // -udp443 只是客户端侧「不拦 UDP 443」的变体，线上协议相同
            if o["flow"] as? String == "xtls-rprx-vision-udp443" { o["flow"] = "xtls-rprx-vision" }
        case "hysteria2":
            if let t = (o["obfs"] as? [String: Any])?["type"] as? String, t.isEmpty || t.lowercased() == "none" { o["obfs"] = nil }
        default: break
        }
        UTLS.sanitize(&o)
    }
}

/// uTLS 指纹归一化 + reality 兜底。所有解析器出站都经 `ProxyNode.make` 走这里。
/// sing-box 对指纹严格：未知值（`none`、大写 `Chrome` 等）直接 `FATAL unknown uTLS fingerprint`；
/// reality 不带 utls 则 `FATAL uTLS is required by reality client`。一个坏节点会拖垮整份配置，故在落盘前修正。
enum UTLS {
    /// sing-box 支持的指纹（对内置 1.13.14 逐个 `sing-box check` 实测；换内核版本时复核）。
    nonisolated static let supported: Set<String> = [
        "chrome", "chrome_psk", "chrome_psk_shuffle", "chrome_padding_psk_shuffle", "chrome_pq", "chrome_pq_psk",
        "firefox", "edge", "safari", "360", "qq", "ios", "android", "random", "randomized",
    ]
    /// reality 缺指纹时的默认值（与 mihomo 行为一致，避免内核拒启）。
    nonisolated static let realityDefault = "chrome"

    /// 归一化订阅给的指纹：小写化；`none`/空/不支持 → nil。
    nonisolated static func normalize(_ fp: String?) -> String? {
        guard let v = fp?.trimmingCharacters(in: .whitespaces).lowercased(), !v.isEmpty else { return nil }
        return supported.contains(v) ? v : nil
    }

    /// 修正出站的 `tls.utls`：非法指纹丢弃；reality 开启而无有效指纹时补默认值。
    nonisolated static func sanitize(_ outbound: inout [String: Any]) {
        guard var t = outbound["tls"] as? [String: Any] else { return }
        var fp: String?
        if let u = t["utls"] as? [String: Any], (u["enabled"] as? Bool) ?? false {
            fp = normalize(u["fingerprint"] as? String)
        }
        let realityOn = ((t["reality"] as? [String: Any])?["enabled"] as? Bool) ?? false
        if fp == nil, realityOn { fp = realityDefault }
        if let fp { t["utls"] = ["enabled": true, "fingerprint": fp] } else { t["utls"] = nil }
        outbound["tls"] = t
    }
}

/// 把订阅内容 / 分享链接解析为 ProxyNode。纯 Foundation，便于命令行独立测试。
enum ShareLinkParser {
    /// 解析订阅正文：通常是 base64(换行分隔的分享链接)，也兼容明文链接列表。
    nonisolated static func parseSubscription(_ raw: String) -> [ProxyNode] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // 含 "://" 说明已是明文链接列表（base64 字母表不含 ':'，纯 base64 绝不含 "://"）→ 不要误当 base64 解码成乱码。
        let body = trimmed.contains("://") ? trimmed : (decodeBase64(trimmed) ?? trimmed)
        return body
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .compactMap(parseLink)
    }

    /// 解析单条分享链接。
    nonisolated static func parseLink(_ link: String) -> ProxyNode? {
        guard let scheme = link.split(separator: ":", maxSplits: 1).first.map(String.init)?.lowercased() else {
            return nil
        }
        switch scheme {
        case "ss": return parseShadowsocks(link)
        case "vmess": return parseVmess(link)
        case "vless": return parseVless(link)
        case "trojan": return parseTrojan(link)
        case "hysteria2", "hy2": return parseHysteria2(link, scheme: scheme + "://")
        case "tuic": return parseTuic(link)
        case "anytls": return parseAnyTLS(link)
        default: return nil
        }
    }

    // MARK: - shadowsocks

    nonisolated private static func parseShadowsocks(_ link: String) -> ProxyNode? {
        var rest = String(link.dropFirst("ss://".count))
        let name = popFragment(&rest)
        // SIP003：plugin=名字;选项。内核没有的插件由启动前校验换成占位并告知用户，别砍掉参数得到必然连不上的节点。
        var plugin: [String] = []
        if let q = rest.firstIndex(of: "?") {
            let query = parseQuery(String(rest[rest.index(after: q)...]))
            plugin = (query["plugin"] ?? "").split(separator: ";", maxSplits: 1).map(String.init)
            rest = String(rest[..<q])
        }

        var method = "", password = "", host = "", port = 0
        if let at = rest.lastIndex(of: "@") {
            // SIP002：ss://base64(method:password)@host:port
            // 明文形式（SS-2022 必用）按 SIP002 会百分号编码；base64 形式的 `=` 也可能写成 %3D
            let userInfo = percentDecoded(String(rest[..<at]))
            let hostPort = String(rest[rest.index(after: at)...])
            let decoded = decodeBase64(userInfo) ?? userInfo
            guard let colon = decoded.firstIndex(of: ":") else { return nil }
            method = String(decoded[..<colon])
            password = String(decoded[decoded.index(after: colon)...])
            guard let hp = splitHostPort(hostPort) else { return nil }
            host = hp.0; port = hp.1
        } else {
            // 旧式：ss://base64(method:password@host:port)
            guard let decoded = decodeBase64(rest), let at = decoded.lastIndex(of: "@") else { return nil }
            let cred = String(decoded[..<at])
            guard let colon = cred.firstIndex(of: ":"), let hp = splitHostPort(String(decoded[decoded.index(after: at)...])) else { return nil }
            method = String(cred[..<colon])
            password = String(cred[cred.index(after: colon)...])
            host = hp.0; port = hp.1
        }
        guard !host.isEmpty, port > 0, !method.isEmpty else { return nil }

        var outbound: [String: Any] = [
            "type": "shadowsocks", "tag": name,
            "server": host, "server_port": port,
            "method": method, "password": password,
        ]
        if let name = plugin.first {
            outbound["plugin"] = ["obfs", "simple-obfs"].contains(name) ? "obfs-local" : name
            if plugin.count > 1 { outbound["plugin_opts"] = plugin[1] }
        }
        return node(name: name, type: "shadowsocks", server: host, port: port, outbound: outbound)
    }

    // MARK: - vmess

    nonisolated private static func parseVmess(_ link: String) -> ProxyNode? {
        let b64 = String(link.dropFirst("vmess://".count))
        guard let json = decodeBase64(b64)?.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else { return nil }

        let host = string(obj["add"])
        let port = intValue(obj["port"])
        let name = string(obj["ps"])
        guard !host.isEmpty, port > 0 else { return nil }

        var outbound: [String: Any] = [
            "type": "vmess", "tag": name,
            "server": host, "server_port": port,
            "uuid": string(obj["id"]),
            "alter_id": intValue(obj["aid"]),
            "security": string(obj["scy"]).isEmpty ? "auto" : string(obj["scy"]),
        ]
        if let t = transport(net: string(obj["net"]), path: string(obj["path"]), host: string(obj["host"]), type: string(obj["type"])) {
            outbound["transport"] = t
        }
        // tls 字段在不同机场的 vmess 分享 JSON 里类型不一：可能是 "tls" / "true" / "1"，也可能是布尔 true。
        let tlsRaw = obj["tls"]
        let tlsOn = (tlsRaw as? Bool == true) || ["tls", "true", "1"].contains(string(tlsRaw).lowercased())
        if tlsOn {
            outbound["tls"] = tls(sni: string(obj["sni"]).isEmpty ? string(obj["host"]) : string(obj["sni"]),
                                  alpn: string(obj["alpn"]), insecure: false, fingerprint: string(obj["fp"]))
        }
        return node(name: name, type: "vmess", server: host, port: port, outbound: outbound)
    }

    // MARK: - vless

    nonisolated private static func parseVless(_ link: String) -> ProxyNode? {
        guard let parsed = parseUserHostQuery(link, scheme: "vless://") else { return nil }
        let q = parsed.query
        var outbound: [String: Any] = [
            "type": "vless", "tag": parsed.name,
            "server": parsed.host, "server_port": parsed.port,
            "uuid": parsed.user,
        ]
        if let flow = q["flow"], !flow.isEmpty { outbound["flow"] = flow }
        if let t = transport(net: q["type"] ?? "", path: q["path"] ?? q["serviceName"] ?? "", host: q["host"] ?? "", type: q["headerType"] ?? "") {
            outbound["transport"] = t
        }
        switch (q["security"] ?? "").lowercased() {
        case "tls":
            outbound["tls"] = tls(sni: q["sni"] ?? q["host"] ?? "", alpn: q["alpn"] ?? "", insecure: q["allowInsecure"] == "1", fingerprint: q["fp"])
        case "reality":
            outbound["tls"] = realityTLS(q)
        default: break
        }
        return node(name: parsed.name, type: "vless", server: parsed.host, port: parsed.port, outbound: outbound)
    }

    // MARK: - trojan

    nonisolated private static func parseTrojan(_ link: String) -> ProxyNode? {
        guard let parsed = parseUserHostQuery(link, scheme: "trojan://") else { return nil }
        let q = parsed.query
        var outbound: [String: Any] = [
            "type": "trojan", "tag": parsed.name,
            "server": parsed.host, "server_port": parsed.port,
            "password": parsed.user,
        ]
        if (q["security"] ?? "").lowercased() == "reality" {
            outbound["tls"] = realityTLS(q)
        } else {
            outbound["tls"] = tls(sni: q["sni"] ?? q["peer"] ?? parsed.host, alpn: q["alpn"] ?? "", insecure: q["allowInsecure"] == "1", fingerprint: q["fp"])
        }
        if let t = transport(net: q["type"] ?? "", path: q["path"] ?? q["serviceName"] ?? "", host: q["host"] ?? "", type: q["headerType"] ?? "") {
            outbound["transport"] = t
        }
        return node(name: parsed.name, type: "trojan", server: parsed.host, port: parsed.port, outbound: outbound)
    }

    // MARK: - hysteria2 / hy2

    nonisolated private static func parseHysteria2(_ link: String, scheme: String) -> ProxyNode? {
        guard let p = parseUserHostQuery(link, scheme: scheme, hopping: true) else { return nil }
        let q = p.query
        var t: [String: Any] = ["enabled": true]
        let sni = q["sni"] ?? q["peer"] ?? ""
        if !sni.isEmpty { t["server_name"] = sni }
        if q["insecure"] == "1" || q["allowInsecure"] == "1" { t["insecure"] = true }
        if let alpn = q["alpn"], !alpn.isEmpty { t["alpn"] = alpn.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
        var o: [String: Any] = [
            "type": "hysteria2", "tag": p.name,
            "server": p.host, "server_port": p.port,
            "password": p.user,
            "tls": t,
        ]
        if let obfs = q["obfs"], !obfs.isEmpty {
            o["obfs"] = ["type": obfs, "password": q["obfs-password"] ?? q["obfs_password"] ?? ""]
        }
        if let hop = p.hop ?? PortHopping(q["mport"] ?? "") { o["server_ports"] = hop.ranges }
        return node(name: p.name, type: "hysteria2", server: p.host, port: p.port, outbound: o)
    }

    // MARK: - tuic

    nonisolated private static func parseTuic(_ link: String) -> ProxyNode? {
        guard let p = parseUserHostQuery(link, scheme: "tuic://") else { return nil }
        let q = p.query
        // user 形如 uuid:password
        let creds = p.user.split(separator: ":", maxSplits: 1).map(String.init)
        let uuid = creds.first ?? ""
        let password = creds.count > 1 ? creds[1] : ""
        guard !uuid.isEmpty else { return nil }
        var t: [String: Any] = ["enabled": true]
        let sni = q["sni"] ?? q["peer"] ?? ""
        if !sni.isEmpty { t["server_name"] = sni }
        if q["allow_insecure"] == "1" || q["allowInsecure"] == "1" || q["insecure"] == "1" { t["insecure"] = true }
        if let alpn = q["alpn"], !alpn.isEmpty { t["alpn"] = alpn.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
        var o: [String: Any] = [
            "type": "tuic", "tag": p.name,
            "server": p.host, "server_port": p.port,
            "uuid": uuid, "password": password, "tls": t,
        ]
        if let cc = q["congestion_control"] ?? q["congestion-control"], !cc.isEmpty { o["congestion_control"] = cc }
        if let urm = q["udp_relay_mode"] ?? q["udp-relay-mode"], !urm.isEmpty { o["udp_relay_mode"] = urm }
        return node(name: p.name, type: "tuic", server: p.host, port: p.port, outbound: o)
    }

    // MARK: - anytls

    nonisolated private static func parseAnyTLS(_ link: String) -> ProxyNode? {
        guard let p = parseUserHostQuery(link, scheme: "anytls://") else { return nil }
        let q = p.query
        var t: [String: Any] = ["enabled": true]
        let sni = q["sni"] ?? q["peer"] ?? ""
        if !sni.isEmpty { t["server_name"] = sni }
        if q["insecure"] == "1" || q["allowInsecure"] == "1" { t["insecure"] = true }
        if let alpn = q["alpn"], !alpn.isEmpty { t["alpn"] = alpn.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
        if let fp = q["fp"], !fp.isEmpty { t["utls"] = ["enabled": true, "fingerprint": fp] }
        let o: [String: Any] = [
            "type": "anytls", "tag": p.name,
            "server": p.host, "server_port": p.port,
            "password": p.user,
            "tls": t,
        ]
        return node(name: p.name, type: "anytls", server: p.host, port: p.port, outbound: o)
    }

    // MARK: - 通用构件

    /// 解析 `scheme user@host:port?query#name` 形式。返回的 user 已做百分号解码，调用方不要再解一次。
    /// hopping：hysteria2 的端口可以是 `443,20000-30000`，也可以省略（默认 443）。
    nonisolated private static func parseUserHostQuery(_ link: String, scheme: String, hopping: Bool = false)
        -> (user: String, host: String, port: Int, query: [String: String], name: String, hop: PortHopping?)? {
        var rest = String(link.dropFirst(scheme.count))
        let name = popFragment(&rest)
        var query: [String: String] = [:]
        if let qi = rest.firstIndex(of: "?") {
            query = parseQuery(String(rest[rest.index(after: qi)...]))
            rest = String(rest[..<qi])
        }
        guard let at = rest.lastIndex(of: "@") else { return nil }
        let user = percentDecoded(String(rest[..<at]))
        let authority = String(rest[rest.index(after: at)...])
        if hopping {
            guard let (host, portText) = splitAuthority(authority) else { return nil }
            let hop = PortHopping(portText ?? "")
            guard let port = hop?.first ?? Int(portText ?? "443") else { return nil }
            return (user, host, port, query, name, hop)
        }
        guard let hp = splitHostPort(authority) else { return nil }
        return (user, hp.0, hp.1, query, name, nil)
    }

    nonisolated private static func transport(net: String, path: String, host: String, type: String) -> [String: Any]? {
        switch net.lowercased() {
        case "ws":
            var t: [String: Any] = ["type": "ws"]
            if !path.isEmpty { t["path"] = path }
            if !host.isEmpty { t["headers"] = ["Host": host] }
            return t
        case "grpc":
            return ["type": "grpc", "service_name": path]
        case "http", "h2":
            var t: [String: Any] = ["type": "http"]
            if !host.isEmpty { t["host"] = [host] }
            if !path.isEmpty { t["path"] = path }
            return t
        case "httpupgrade":
            var t: [String: Any] = ["type": "httpupgrade"]
            if !path.isEmpty { t["path"] = path }
            if !host.isEmpty { t["host"] = host }
            return t
        case "", "tcp", "raw", "none", "original":   // original：trojan-go 链接里的「无传输层」
            return nil // 无 transport
        default:
            // 内核没有的传输方式（xhttp、kcp 等）：原样写进去由启动前校验换成占位，别冒充 TCP
            return ["type": net.lowercased()]
        }
    }

    nonisolated private static func tls(sni: String, alpn: String, insecure: Bool, fingerprint: String? = nil) -> [String: Any] {
        var t: [String: Any] = ["enabled": true]
        if !sni.isEmpty { t["server_name"] = sni }
        if insecure { t["insecure"] = true }
        if !alpn.isEmpty { t["alpn"] = alpn.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) } }
        if let fp = fingerprint, !fp.isEmpty { t["utls"] = ["enabled": true, "fingerprint": fp] }
        return t
    }

    /// `security=reality` 的 TLS：pbk/sid + sni/alpn/fp（缺 fp 由 `UTLS.sanitize` 补默认）。
    nonisolated private static func realityTLS(_ q: [String: String]) -> [String: Any] {
        var t = tls(sni: q["sni"] ?? "", alpn: q["alpn"] ?? "", insecure: false, fingerprint: q["fp"])
        t["reality"] = ["enabled": true, "public_key": q["pbk"] ?? "", "short_id": q["sid"] ?? ""]
        return t
    }

    nonisolated private static func node(name: String, type: String, server: String, port: Int, outbound: [String: Any]) -> ProxyNode? {
        ProxyNode.make(name: name, type: type, server: server, port: port, outbound: outbound)
    }

    // MARK: - 小工具

    /// 百分号解码；含裸 `%` 等无法解码的内容时原样返回。
    nonisolated private static func percentDecoded(_ s: String) -> String { s.removingPercentEncoding ?? s }

    nonisolated private static func popFragment(_ s: inout String) -> String {
        guard let h = s.firstIndex(of: "#") else { return "" }
        let frag = String(s[s.index(after: h)...])
        s = String(s[..<h])
        return frag.removingPercentEncoding ?? frag
    }

    nonisolated private static func splitHostPort(_ s: String) -> (String, Int)? {
        guard let (host, portText) = splitAuthority(s), let port = portText.flatMap({ Int($0) }) else { return nil }
        return (host, port)
    }

    /// `host:port` → 主机与端口原文（没写端口 → nil）。标准写法里 `?` 之前可以有 `/`，从它开始不属于主机部分。
    nonisolated private static func splitAuthority(_ text: String) -> (String, String?)? {
        let s = String(text.prefix { $0 != "/" })
        // IPv6 字面量：[2001:db8::1]:443 —— 不能用 lastIndex(of: ":") 切，会把地址里的冒号当分隔符。
        if s.hasPrefix("["), let close = s.firstIndex(of: "]") {
            let host = String(s[s.index(after: s.startIndex)..<close])
            let after = s[s.index(after: close)...]
            if after.isEmpty { return (host, nil) }
            return after.hasPrefix(":") ? (host, String(after.dropFirst())) : nil
        }
        guard let colon = s.lastIndex(of: ":") else { return (s, nil) }
        return (String(s[..<colon]), String(s[s.index(after: colon)...]))
    }

    nonisolated private static func parseQuery(_ s: String) -> [String: String] {
        var out: [String: String] = [:]
        for pair in s.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            guard let k = kv.first.map(String.init) else { continue }
            let v = kv.count > 1 ? String(kv[1]) : ""
            out[k] = v.removingPercentEncoding ?? v
        }
        return out
    }

    /// 宽松 base64 解码（补齐 padding、支持 URL-safe）；失败返回 nil。
    nonisolated private static func decodeBase64(_ s: String) -> String? {
        var str = String(s.filter { !$0.isWhitespace })   // 有的机场按 76 列折行
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let pad = str.count % 4
        if pad > 0 { str += String(repeating: "=", count: 4 - pad) }
        guard let data = Data(base64Encoded: str),
              let decoded = String(data: data, encoding: .utf8) else { return nil }
        return decoded
    }

    nonisolated private static func string(_ v: Any?) -> String {
        if let s = v as? String { return s }
        if let i = v as? Int { return String(i) }
        return ""
    }

    nonisolated private static func intValue(_ v: Any?) -> Int {
        // 仅用于 port 与 alter_id，二者都是 uint16；范围外一律取 0
        // （端口 0 会被上层 port>0 守卫丢弃该节点，好过让畸形端口把整份配置喂崩内核）。
        if let i = v as? Int { return (0...65535).contains(i) ? i : 0 }
        if let s = v as? String { return Int(s).map { (0...65535).contains($0) ? $0 : 0 } ?? 0 }
        // Int(Double) 对超出 Int 范围的值是不可捕获的 fatalError：恶意/畸形订阅里 "port": 1e20
        // （JSONSerialization 解析为 Double，as? Int 失配落到这里）会直接崩掉整个 app。先做有限性+范围校验。
        if let d = v as? Double { return d.isFinite && d >= 0 && d <= Double(UInt16.max) ? Int(d) : 0 }
        return 0
    }
}
