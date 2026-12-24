import Foundation

/// IP / 网段输入的统一校验与规整。
enum CIDR {
    /// 规整为内核可接受的 `地址/前缀`；裸 IP 补成单地址（/32、/128）；非法返回 nil。
    /// 系统的 inet_pton / Int() 比内核宽松：IPv4 段前导零、`%en0`、`/024`、`/+8` 都会放过，而内核会因此拒绝整份配置。
    nonisolated static func normalized(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespaces)
        let parts = t.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard let ip = parts.first, !ip.contains("%") else { return nil }
        var v4 = in_addr(), v6 = in6_addr()
        let address: String, maxPrefix: Int
        if inet_pton(AF_INET, ip, &v4) == 1 {
            // 前导零有八进制 / 十进制两种读法，不替用户猜
            guard !ip.split(separator: ".").contains(where: { $0.count > 1 && $0.hasPrefix("0") }) else { return nil }
            (address, maxPrefix) = (ip, 32)
        } else if inet_pton(AF_INET6, ip, &v6) == 1 {
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &v6, &buf, socklen_t(buf.count)) != nil else { return nil }
            (address, maxPrefix) = (String(cString: buf), 128)
        } else { return nil }
        guard parts.count == 2 else { return "\(address)/\(maxPrefix)" }
        guard let n = Int(parts[1]), String(n) == parts[1], (0...maxPrefix).contains(n) else { return nil }
        return "\(address)/\(n)"
    }

    /// 按逗号 / 换行切分并找出非法项（供输入框报错）。
    nonisolated static func invalidItems(in text: String) -> [String] {
        items(in: text).filter { normalized($0) == nil }
    }

    nonisolated static func items(in text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0 == "，" || $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}
