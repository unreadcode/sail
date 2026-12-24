import Foundation

enum SpecialOutbound {
    nonisolated static let direct = "direct"
    /// 分组里的 REJECT 成员对应的拦截出站 tag。
    nonisolated static let reject = "REJECT"
    nonisolated static let blocked: Set<String> = ["reject", "reject-drop", "pass", "block", "dns"]
    nonisolated static let all: Set<String> = blocked.union([direct])

    nonisolated static func isSpecial(_ name: String) -> Bool {
        all.contains(name.lowercased())
    }

    /// 内置名区分大小写：`Reject` 可以是机场自己的组名。
    nonisolated static func isReject(_ name: String) -> Bool {
        name == reject || name == "REJECT-DROP"
    }

    nonisolated static func isBlocked(_ name: String) -> Bool {
        blocked.contains(name.lowercased())
    }
}
