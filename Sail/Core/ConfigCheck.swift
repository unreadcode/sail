import Foundation

/// 用内置内核的 `sing-box check` 校验配置。只解析与构造、不监听端口也不联网，几百节点的配置约几十毫秒。
enum ConfigCheck {
    enum Outcome: Equatable, Sendable {
        case ok
        case failed(String)     // 内核给出的原因（已去掉颜色码、FATAL 前缀与临时路径）
        case unavailable        // 没有内核 / 跑不起来 / 超时：无从判断，调用方不应据此拦截
    }

    static func run(_ config: [String: Any]) async -> Outcome {
        guard let data = try? JSONSerialization.data(withJSONObject: config) else { return .unavailable }
        return await Task.detached(priority: .userInitiated) { runBlocking(data) }.value
    }

    nonisolated private static func runBlocking(_ data: Data) -> Outcome {
        guard FileManager.default.isExecutableFile(atPath: KernelPaths.binary.path) else { return .unavailable }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("sail-check-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        // 配置含节点凭据：仅属主可读
        guard FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            return .unavailable
        }
        let p = Process()
        p.executableURL = KernelPaths.binary
        p.arguments = ["check", "-c", tmp.path]
        let errPipe = Pipe()
        p.standardError = errPipe
        p.standardOutput = FileHandle.nullDevice
        do { try p.run() } catch { return .unavailable }
        // 兜底超时：校验卡住不能拖死启动流程
        let pid = p.processIdentifier
        let killer = DispatchWorkItem { if p.isRunning { kill(pid, SIGKILL) } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: killer)
        let err = errPipe.fileHandleForReading.readDataToEndOfFile()   // 先读完再等退出，避免管道写满互等
        p.waitUntilExit()
        killer.cancel()
        if p.terminationReason == .uncaughtSignal { return .unavailable }
        if p.terminationStatus == 0 { return .ok }
        return .failed(clean(String(decoding: err, as: UTF8.self), path: tmp.path, code: p.terminationStatus))
    }

    nonisolated static func clean(_ raw: String, path: String, code: Int32 = 1) -> String {
        let text = raw.replacingOccurrences(of: "\u{001B}\\[[0-9;]*m", with: "", options: .regularExpression)
            .replacingOccurrences(of: "decode config at \(path): ", with: "")
        // 可能先有若干告警行，真正的原因在 FATAL 行（没有则取最后一行）
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let line = lines.last { $0.hasPrefix("FATAL") } ?? lines.last ?? ""
        let reason = line.replacingOccurrences(of: "^FATAL\\[[0-9]+\\]\\s*", with: "", options: .regularExpression)
        return reason.isEmpty ? "exit code \(code)" : reason
    }

    /// 从错误信息里取出问题出站在 `outbounds` 中的下标。两种形态：
    /// 解码失败 `outbounds[7].server_port: …`、构造失败 `initialize outbound[9]: …`。与具体出站无关的错误返回 nil。
    nonisolated static func outboundIndex(in reason: String) -> Int? {
        index("^(initialize outbound|outbounds)\\[[0-9]+\\]", in: reason)
    }

    /// 问题路由规则在 `route.rules` 中的下标（规则集文件自身的错误是 `parse rule-set[N]: …`，不算）。
    nonisolated static func routeRuleIndex(in reason: String) -> Int? {
        index("^(initialize router: (parse )?rule|route\\.rules)\\[[0-9]+\\]", in: reason)
    }

    /// 问题 DNS 规则在 `dns.rules` 中的下标。
    nonisolated static func dnsRuleIndex(in reason: String) -> Int? {
        index("^(initialize dns router: (parse )?(dns )?rule|dns\\.rules)\\[[0-9]+\\]", in: reason)
    }

    /// 问题规则集在 `route.rule_set` 中的下标。
    nonisolated static func ruleSetIndex(in reason: String) -> Int? {
        index("^initialize router: (parse|initialize) rule-set\\[[0-9]+\\]", in: reason)
    }

    nonisolated private static func index(_ pattern: String, in reason: String) -> Int? {
        guard let r = reason.range(of: pattern, options: .regularExpression) else { return nil }
        return Int(reason[r].filter(\.isNumber))
    }

    /// 单独检查一批出站，找出内核不接受的全部（原下标 → 原因）。check 每次只报一个错，故分组并行、逐个换成占位继续。
    static func badOutbounds(_ outbounds: [[String: Any]]) async -> [Int: String] {
        let groups = 6
        let chunks = (0..<groups).map { g in outbounds.indices.filter { $0 % groups == g } }.filter { !$0.isEmpty }
        return await withTaskGroup(of: [Int: String].self) { group in
            for chunk in chunks {
                // 去掉 detour：只查出站自身写得对不对，它引用的目标不在这份配置里
                var outs = chunk.map { i -> [String: Any] in
                    var o = outbounds[i]
                    o["tag"] = "n\(i)"; o["detour"] = nil
                    return o
                }
                group.addTask { @MainActor in
                    var bad: [Int: String] = [:]
                    while case .failed(let reason) = await run(["outbounds": outs]),
                          let k = outboundIndex(in: reason), outs.indices.contains(k), bad[chunk[k]] == nil {
                        bad[chunk[k]] = reason.replacingOccurrences(of: "^(initialize outbound|outbounds)\\[[0-9]+\\][:.]?\\s*",
                                                                    with: "", options: .regularExpression)
                        outs[k] = ["type": "block", "tag": "n\(chunk[k])"]
                    }
                    return bad
                }
            }
            return await group.reduce(into: [:]) { $0.merge($1) { a, _ in a } }
        }
    }
}
