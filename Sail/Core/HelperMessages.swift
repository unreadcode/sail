import Foundation

/// root helper（`Helper/main.swift`）回传的错误 / 写进 kernel.log 的提示是固定中文（或少量英文）文案：
/// helper 是无 bundle 的 root 守护进程，没有本地化资源，且改它要 +1 `kHelperVersion` 触发全员重装弹密码。
/// 故在 app 侧按原文映射成本地化文案——旧版已装的 helper 也能直接受益。
/// **改 helper 的错误 / notes 文案时必须同步这里**，否则该条会原样（中文）显示。
enum HelperMessages {
    /// helper `start` 失败时 `error` 字段 → 本地化。未识别的原样返回。
    nonisolated static func localize(_ raw: String) -> String {
        switch raw {
        case "配置无效": return String(localized: "配置无效")
        case "配置序列化失败": return String(localized: "配置序列化失败")
        case "配置含仅大小写不同的重复字段，已拒绝": return String(localized: "配置含仅大小写不同的重复字段，已拒绝")
        case "内核未安装到特权目录": return String(localized: "内核未安装到特权目录")
        case "内核二进制非 root 所有，拒绝": return String(localized: "内核二进制非 root 所有，拒绝")
        case "写配置失败": return String(localized: "写配置失败")
        case "建管道失败": return String(localized: "建管道失败")
        case "设置日志管道 CLOEXEC 失败": return String(localized: "设置日志管道 CLOEXEC 失败")
        case "bad request": return String(localized: "helper 请求格式错误")
        case "empty config": return String(localized: "配置为空")
        case "invalid config json": return String(localized: "配置不是合法的 JSON 对象")
        case "start failed": return String(localized: "helper 启动内核失败")
        case "unknown cmd": return String(localized: "helper 不支持该命令（版本过旧？）")
        default: break
        }
        // 带参数的文案：按 helper 的固定前后缀拆出参数
        if let code = between(raw, "spawn 失败(", ")") {
            return String(localized: "启动内核进程失败（\(code)）")
        }
        let deny = "配置含 root 下不允许的", rejected = "，已拒绝"
        if let mid = between(raw, deny, rejected) {
            let m = mid.trimmingCharacters(in: .whitespaces)
            if m.hasPrefix("字段 ") {
                let field = String(m.dropFirst("字段 ".count))
                return String(localized: "配置含 TUN（root）模式下不允许的字段 \(field)，已拒绝")
            }
            if m.hasSuffix(" 段") {
                let section = String(m.dropLast(" 段".count))
                return String(localized: "配置含 TUN（root）模式下不允许的 \(section) 段，已拒绝")
            }
            if let r = m.range(of: " 类型 ") {
                let section = String(m[..<r.lowerBound]), type = String(m[r.upperBound...])
                return String(localized: "配置含 TUN（root）模式下不允许的 \(section) 类型 \(type)，已拒绝")
            }
        }
        return raw
    }

    /// helper 写进 kernel.log 的 `[helper] …` 提示行 → 本地化；其它行（sing-box 自身输出）原样。
    nonisolated static func localizeLogLine(_ line: String) -> String {
        let prefix = "[helper] "
        guard line.hasPrefix(prefix) else { return line }
        let note = String(line.dropFirst(prefix.count))
        let text: String
        switch note {
        case "已忽略 log.output（TUN 模式内核日志固定写入 kernel.log）":
            text = String(localized: "已忽略 log.output（TUN 模式内核日志固定写入 kernel.log）")
        case "cache_file.path 已改写为工作目录内 cache.db":
            text = String(localized: "cache_file.path 已改写为工作目录内 cache.db")
        case "clash_api.external_ui 已改写为工作目录内 ui":
            text = String(localized: "clash_api.external_ui 已改写为工作目录内 ui")
        default:
            return line
        }
        return prefix + text
    }

    nonisolated private static func between(_ s: String, _ head: String, _ tail: String) -> String? {
        guard s.hasPrefix(head), s.hasSuffix(tail), s.count >= head.count + tail.count else { return nil }
        return String(s.dropFirst(head.count).dropLast(tail.count))
    }
}
