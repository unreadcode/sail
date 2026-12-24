import Foundation
import SystemConfiguration

/// 接管 / 释放 macOS 系统代理（HTTP / HTTPS / SOCKS）。
/// 连接内核时设到本地混合端口，断开时撤下——否则流量不会经过 Sail。
/// 用 SystemConfiguration 读现状（快、不起子进程），用 networksetup 写（不需要授权）。
///
/// 接管前先记下用户原来的代理（如公司代理），撤下时还原；只动「现在确实指向 Sail」的项，
/// 期间被用户或别的软件改过的不碰。记录落盘，强杀 / 崩溃后下次撤下仍能还原。
enum SystemProxy {
    // MARK: 状态与方案（纯函数，便于测试）

    enum Kind: String, CaseIterable, Codable {
        case http, https, socks

        nonisolated var tool: String {
            switch self {
            case .http: "webproxy"
            case .https: "securewebproxy"
            case .socks: "socksfirewallproxy"
            }
        }
        /// 系统配置字典里的键前缀。
        nonisolated var key: String {
            switch self {
            case .http: "HTTP"
            case .https: "HTTPS"
            case .socks: "SOCKS"
            }
        }
    }

    nonisolated struct Entry: Codable, Equatable {
        var enabled: Bool
        var host: String
        var port: Int
        var auth = false   // 带用户名：密码读不回来
    }

    nonisolated struct Service {
        var id: String
        var name: String
        var enabled = true
        var entries: [String: Entry] = [:]   // Kind.rawValue → 当前设置
        var readable = true                  // false = 读不到现状，只能照旧全部覆盖 / 关闭
    }

    nonisolated struct Record: Codable, Equatable {
        var ports: Set<Int> = []                       // Sail 设过的端口：据此认出哪些是自己设的
        var saved: [String: [String: Entry]] = [:]     // 服务 ID → 协议 → 用户原来的设置
        var needPassword: [String]? = nil              // 退出时还原的带密码代理：下次启动再提醒（可选：旧文件里没有）
    }

    nonisolated struct Step { var service: Service; var kind: Kind; var commands: [[String]] }

    nonisolated private static func isLoopback(_ host: String) -> Bool { ["127.0.0.1", "localhost", "::1"].contains(host.lowercased()) }

    nonisolated private static func isOurs(_ e: Entry, _ ports: Set<Int>) -> Bool { e.host == "127.0.0.1" && ports.contains(e.port) }

    nonisolated static func enableSteps(_ services: [Service], port: Int, record: inout Record, skipping: Set<String> = []) -> [Step] {
        record.ports.insert(port)
        var steps: [Step] = []
        for s in services where s.enabled && !skipping.contains(s.id) {
            for kind in Kind.allCases {
                if let cur = s.entries[kind.rawValue], !cur.host.isEmpty {
                    if !isOurs(cur, record.ports) {
                        record.saved[s.id, default: [:]][kind.rawValue] = cur   // 不是 Sail 设的，就是用户眼下的设置
                    } else if cur.enabled, cur.port == port {
                        continue
                    }
                } else if s.readable {
                    record.saved[s.id]?[kind.rawValue] = nil   // 用户已清空
                }
                steps.append(Step(service: s, kind: kind, commands: [["-set\(kind.tool)", s.name, "127.0.0.1", "\(port)"]]))
            }
        }
        return steps
    }

    /// 含已停用的服务：接管期间被停用的，重新启用时不能还指着死端口。
    /// listening：本机端口是否有人在听。原来指向本机别的代理软件、而它已退出时，还原但不启用，免得断网。
    nonisolated static func disableSteps(_ services: [Service], record: inout Record, listening: (Int) -> Bool) -> [Step] {
        var steps: [Step] = []
        for s in services {
            for kind in Kind.allCases {
                let off = ["-set\(kind.tool)state", s.name, "off"]
                guard s.readable else { steps.append(Step(service: s, kind: kind, commands: [off])); continue }
                guard let cur = s.entries[kind.rawValue], isOurs(cur, record.ports) else {
                    record.saved[s.id]?[kind.rawValue] = nil   // 已被改成别的：以现在的为准
                    continue
                }
                if let old = record.saved[s.id]?[kind.rawValue] {
                    // 原来的端口后来成了 Sail 自己的端口：在听的是 Sail，不能算那个软件还活着
                    let on = old.enabled && !isOurs(old, record.ports) && (!isLoopback(old.host) || listening(old.port))
                    let set = ["-set\(kind.tool)", s.name, old.host, "\(old.port)"]   // 会顺带启用
                    steps.append(Step(service: s, kind: kind, commands: on ? [set] : [set, off]))
                } else if cur.enabled {
                    steps.append(Step(service: s, kind: kind, commands: [off]))
                }
            }
        }
        return steps
    }

    // MARK: 执行

    /// 串行队列：enable/disable 多由 Task.detached 触发（启动/崩溃/退出），并发跑会让 networksetup
    /// 命令交错，留下半开半关的不确定状态。全部经此队列序列化，保证每次操作整体原子、按事件顺序落定。
    nonisolated private static let queue = DispatchQueue(label: "com.sail.systemproxy")

    // 以下仅在 queue 内读写
    /// app 正在退出：此后的 enable 一律忽略，防止排在退出收尾之后的后台任务又把代理设回死端口。
    nonisolated(unsafe) private static var closed = false
    nonisolated(unsafe) private static var record: Record?
    nonisolated(unsafe) private static var configured: Set<String> = []   // 本次接管已处理过的服务

    /// onlyNew：只处理接管之后才出现 / 才启用的网络服务，不去抢用户期间改过的。
    nonisolated static func enable(port: Int, onlyNew: Bool = false) {
        queue.sync {
            guard !closed else { return }
            let services = currentServices()
            var rec = storedRecord() ?? Record()
            let steps = enableSteps(services, port: port, record: &rec, skipping: onlyNew ? configured : [])
            saveRecord(rec)   // 先落盘再改系统设置：中途被杀也能还原
            for step in steps { for c in step.commands { run(c) } }
            let ids = services.filter(\.enabled).map(\.id)
            configured = onlyNew ? configured.union(ids) : Set(ids)
        }
    }

    /// final=true：app 退出时调用，撤下后不再接受 enable。返回需要用户重新填写密码的服务名。
    /// ports：Sail 眼下用的端口。没有记录可查时（旧版本强退后升级、记录损坏）据此认出自己设的。
    @discardableResult
    nonisolated static func disable(ports: Set<Int>, final: Bool = false) -> [String] {
        queue.sync {
            if final { closed = true }
            configured = []
            let known = storedRecord()
            var rec = known ?? Record(ports: ports)
            let services = currentServices()
            let steps = disableSteps(services, record: &rec) { KernelRunner.portListening($0) }
            var needPassword: [String] = []
            var allOK = true
            for step in steps {
                var ok = true
                for c in step.commands where run(c).status != 0 { ok = false }
                if !ok { allOK = false }
                guard ok, let old = rec.saved[step.service.id]?[step.kind.rawValue] else { continue }   // 没成功的留着，下次再还原
                rec.saved[step.service.id]?[step.kind.rawValue] = nil
                if old.auth, !needPassword.contains(step.service.name) { needPassword.append(step.service.name) }
            }
            rec.saved = rec.saved.filter { !$0.value.isEmpty }
            // 全部撤干净了就忘掉用过的端口：以后别的代理软件用到它，才不会被当成 Sail 设的
            if allOK, rec.saved.isEmpty, !services.isEmpty, services.allSatisfy(\.readable) { rec.ports = [] }
            if final, !needPassword.isEmpty { rec.needPassword = needPassword }
            saveRecord(rec)
            return needPassword
        }
    }

    nonisolated private static var recordURL: URL { KernelPaths.supportDir.appendingPathComponent("system-proxy.json") }

    /// 取出上次退出时留下的「需要重新填写密码」的服务名（取一次即清）。
    nonisolated static func takePendingPasswordNotice() -> [String] {
        queue.sync {
            guard var rec = storedRecord(), let names = rec.needPassword else { return [] }
            rec.needPassword = nil
            saveRecord(rec)
            return names
        }
    }

    nonisolated private static func storedRecord() -> Record? {
        record ?? (try? Data(contentsOf: recordURL)).flatMap { try? JSONDecoder().decode(Record.self, from: $0) }
    }

    nonisolated private static func saveRecord(_ new: Record) {
        guard new != record else { return }
        record = new
        try? FileManager.default.createDirectory(at: KernelPaths.supportDir, withIntermediateDirectories: true)
        try? JSONEncoder().encode(new).write(to: recordURL, options: .atomic)
    }

    /// 当前网络位置的服务及其代理设置，按 networksetup 认得的服务名过滤。
    nonisolated private static func currentServices() -> [Service] {
        // 首行是说明文字；名字前的 * 表示已停用
        let listed = (run(["-listallnetworkservices"]).out ?? "").split(separator: "\n").dropFirst()
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            .map { $0.hasPrefix("*") ? (String($0.dropFirst()), false) : ($0, true) }
        guard let prefs = SCPreferencesCreate(nil, "Sail" as CFString, nil),
              let set = SCNetworkSetCopyCurrent(prefs),
              let all = SCNetworkSetCopyServices(set) as? [SCNetworkService], !all.isEmpty else {
            return listed.map { Service(id: $0.0, name: $0.0, enabled: $0.1, readable: false) }
        }
        let names = Set(listed.map(\.0))
        return all.compactMap { svc in
            guard let id = SCNetworkServiceGetServiceID(svc) as String?, let name = SCNetworkServiceGetName(svc) as String?,
                  names.isEmpty || names.contains(name) else { return nil }
            let conf = SCNetworkServiceCopyProtocol(svc, kSCNetworkProtocolTypeProxies)
                .flatMap { SCNetworkProtocolGetConfiguration($0) as? [String: Any] } ?? [:]
            var entries: [String: Entry] = [:]
            for k in Kind.allCases {
                guard let host = conf["\(k.key)Proxy"] as? String else { continue }
                entries[k.rawValue] = Entry(enabled: (conf["\(k.key)Enable"] as? Int ?? 0) != 0, host: host,
                                            port: conf["\(k.key)Port"] as? Int ?? 0, auth: conf["\(k.key)User"] != nil)
            }
            return Service(id: id, name: name, enabled: SCNetworkServiceGetEnabled(svc), entries: entries)
        }
    }

    @discardableResult
    nonisolated private static func run(_ args: [String]) -> (status: Int32, out: String?) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
        p.arguments = args
        let outPipe = Pipe(), errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
        do { try p.run() } catch {
            NSLog("%@", "[Sail] networksetup 无法启动(\(args.first ?? "")): \(error.localizedDescription)")
            return (-1, nil)
        }
        let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
        let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        p.waitUntilExit()
        // networksetup 失败（服务名不存在/权限/服务异常）返回非 0，错误以 "** Error:" 打到 stdout。
        // 静默吞掉会让「以为设/撤了代理其实没生效」无从察觉——尤其 disable 失败会把用户留在指向死端口的黑洞里。
        if p.terminationStatus != 0 {
            let msg = ((out ?? "") + err).trimmingCharacters(in: .whitespacesAndNewlines)
            NSLog("%@", "[Sail] networksetup 失败(\(p.terminationStatus)) args=\(args.joined(separator: " ")) msg=\(msg)")
        }
        return (p.terminationStatus, out)
    }

    // MARK: 监听网络变化

    nonisolated(unsafe) private static var watcher: SCDynamicStore?

    /// 网络服务增减、启停或主网络切换时通知 KernelRunner。可重复调用，只会建一次。
    /// 不监听各服务的代理设置本身：那是 enable 自己会写的，会循环触发。
    nonisolated static func watchNetwork() {
        queue.async {
            guard watcher == nil,
                  let store = SCDynamicStoreCreate(nil, "Sail" as CFString, { _, _, _ in
                      Task { @MainActor in KernelRunner.shared.networkChanged() }
                  }, nil) else { return }
            SCDynamicStoreSetNotificationKeys(store, ["State:/Network/Global/IPv4", "Setup:/Network/Global/IPv4"] as CFArray, nil)
            SCDynamicStoreSetDispatchQueue(store, queue)
            watcher = store
        }
    }
}
