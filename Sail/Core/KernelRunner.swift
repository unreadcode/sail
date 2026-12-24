import Foundation
import Observation

/// 一行内核日志：id 为单调递增序号（跨封顶裁剪稳定，供列表做稳定 diff），text 保留原始 ANSI。
struct LogLine: Identifiable, Equatable {
    let id: Int
    let text: String
}

/// 负责把 sing-box 作为子进程启动 / 停止，并捕获日志与运行状态。
/// 全局唯一（系统中只应有一个内核进程）。
@MainActor
@Observable
final class KernelRunner {
    static let shared = KernelRunner()

    enum RunState: Equatable { case stopped, starting, running, stopping }

    // MARK: 对外状态
    private(set) var runState: RunState = .stopped
    private(set) var startedAt: Date?
    var errorMessage = ""
    private(set) var logLines: [LogLine] = []
    private var logSeq = 0

    var isRunning: Bool { runState == .running }
    var isBusy: Bool { runState == .starting || runState == .stopping }

    private var process: Process?
    private var ranViaHelper = false   // 本次内核是否由特权 helper(root) 启动（TUN 模式）
    private var helperStaleChecked = false   // 本会话是否已做过 helper 过期检查（只做一次，免重复弹授权）
    /// 规则集下载专用入站（只听本机，固定走主选择器，见 RuleSetFiles）。每次启动换端口，不能在 makeConfig 里挑：配置会每次都不同。
    private(set) static var fetchPort = ClashAPI.freePort()
    nonisolated static let fetchInboundTag = "sail-fetch"
    private var lastAppliedConfig: [String: Any]?   // 最近一次启动所用配置；用于「无变化跳过重启」
    private var startFailed = false          // 上次启动失败 / 连崩后已放弃自动重启：用户改了配置就该再试一次
    private var activeMixedPort = SettingsStore.defaultPort   // 当前内核实际监听的 mixed 端口（设置里的可能刚改、尚未重启生效）
    /// 内核不接受的节点：outboundJSON → 原因。启动前校验时发现，本次运行期间以占位代替；订阅刷新后内容变了自然重新尝试。
    private(set) var rejectedNodes: [String: String] = [:]
    /// 内核不接受的路由 / DNS 规则（归一化 JSON），不放进配置。每次启动重新判定：规则能否成立取决于当时有哪些组、规则集。
    private var skippedRules: Set<String> = []
    private var systemProxyTask: Task<Void, Never>?   // 串行化系统代理的接管 / 撤下
    private var networkTask: Task<Void, Never>?
    private var systemProxyApplied = false            // 本会话是否向系统写过代理且尚未撤下（退出收尾据此兜底）
    private let maxLogLines = 2000

    // 内核异常退出后的自动重启：限次 + 退避，避免坏配置导致的无限快速重启循环
    private var crashCount = 0
    private var autoRestartTask: Task<Void, Never>?
    private var helperWatchTask: Task<Void, Never>?   // helper 模式：轮询内核存活，崩溃则重启
    private var helperLogTask: Task<Void, Never>?      // helper 模式：tail 内核日志文件
    private var lifecycleTask: Task<Void, Never>?      // 串行化 start/stop/restart：一次只跑一个，杜绝快速开关 TUN 时两个内核抢 7890
    private static let maxAutoRestarts = 3

    private init() {}

    // MARK: 动作

    /// 串行化所有生命周期操作：上一个 start/stop/restart 完整跑完，下一个才开始。
    /// 杜绝「快速开关 TUN 时两次 restart 重叠 → 一个起 root 内核、一个起用户态内核，两者抢同一个 7890」的竞态。
    /// 内部 core 之间互调（restartCore→stop/startCore）不再经此，避免自我等待死锁。
    private func serialized(_ op: @MainActor @escaping () async -> Void) async {
        let prev = lifecycleTask
        let task = Task { @MainActor in
            await prev?.value
            await op()
        }
        lifecycleTask = task
        await task.value
    }

    func toggle() async {
        await serialized {
            if self.runState == .stopped { await self.startCore() } else { await self.stopCore() }
        }
    }

    func start(auto: Bool = false) async {
        await serialized { await self.startCore(auto: auto) }
    }

    func stop() async {
        await serialized { await self.stopCore() }
    }

    /// 重启内核（切换节点等场景）：停止后等状态落定再启动。
    func restart() async {
        await serialized { await self.restartCore() }
    }

    private func restartCore() async {
        await stopCore()
        for _ in 0..<40 where runState != .stopped {
            try? await Task.sleep(for: .milliseconds(50))
        }
        await startCore()
    }

    /// auto=true 表示由「异常退出自动重启」触发，不重置崩溃计数；手动/常规启动会清零并取消待重启。
    private func startCore(auto: Bool = false) async {
        guard runState == .stopped else { return }
        // 立刻占位为 .starting（同步执行，guard 到这里之间没有 await）：否则两个并发的 start() 会双双通过上面的
        // `.stopped` 判断、各自起一个内核——clash_api 端口已随机化不再撞，但 mixed 入站端口是固定的，
        // 第二个内核 bind 127.0.0.1:7890 失败 → FATAL → 触发限次自动重启 → 反复刷「address already in use」。
        // （切 TUN 时尤甚：托盘/概览两个开关 + 托盘重启 + 订阅自动更新 + 看门狗重启都可能并发进来。）
        runState = .starting
        startFailed = false
        errorMessage = ""
        if !auto {
            crashCount = 0
            autoRestartTask?.cancel(); autoRestartTask = nil
        }

        // 首次运行从 app 包内播种内核 + geo 规则集（无需联网，避免「没代理装不了内核 / 起不来」的死循环）
        await Task.detached {
            Self.seedKernelFromBundleIfNeeded()
            GeoData.seedFromBundleIfNeeded()
        }.value

        guard FileManager.default.fileExists(atPath: KernelPaths.binary.path) else {
            runState = .stopped   // 复位占位，否则卡死在 .starting（isBusy 永真）
            errorMessage = String(localized: "未检测到内核，请先到「设置」安装 sing-box")
            disableSystemProxyIfNeeded()   // 内核起不来：撤掉系统代理，避免指向死端口黑洞断网
            return
        }

        logLines.removeAll()
        Task { [weak self] in   // 清空日志之后再写，否则提醒会被清掉
            self?.logPasswordNotice(await Task.detached { SystemProxy.takePendingPasswordNotice() }.value)
        }

        // clash_api 每次启动换一个新的空闲端口：避免重绑上一内核刚优雅退出、仍处 TIME_WAIT 的端口
        // （clash server 未设 SO_REUSEADDR → 重绑同端口 address already in use → FATAL），也顺带躲开别的 Clash 客户端的固定 9090。
        TrafficMonitor.apiPort = ClashAPI.freePort()
        repeat { Self.fetchPort = ClashAPI.freePort() } while Self.fetchPort == TrafficMonitor.apiPort

        // 清理上次残留的孤儿内核：app 被强杀/崩溃时 terminationHandler 没跑到，
        // 旧 sing-box 仍占着 clash_api/本地端口，新内核会因端口冲突 code 1 退出。
        await Task.detached { Self.killStrayKernels() }.value

        // TUN 需 root：经特权 helper 以 root 起内核（替代 setuid）。helper 未装则先弹一次管理员授权安装。
        if SettingsStore.shared.tunEnabled {
            if await !prepareHelper(auto: auto) {
                // 用户拒绝授权 / 安装失败：关掉 TUN 开关，退回用户态内核继续，别让用户连原本可用的代理也没了。
                SettingsStore.shared.revertTunAfterInstallFailure()
                errorMessage = String(localized: "未能安装 TUN 特权组件（需管理员授权）")
            }
        }

        let useHelper = SettingsStore.shared.tunEnabled && HelperManager.isInstalled
        appendLogs([useHelper ? String(localized: "[启动] TUN(root) 模式") : String(localized: "[启动] 用户态")])

        // 用户态启动前，确保 mixed 端口真正空出来再 spawn。关 TUN 是「停 root 内核 → 起用户态内核」，两者绑同一 7890。
        // 关键：单次 stopKernel 不可靠——TUN 优雅拆除慢 / helper 忙时它会在 root 内核真正退出前就返回甚至超时，
        // 且 handleHelperCrash 误判崩溃时只把状态置 stopped、并没真停掉内核。此时立刻 bind 7890 必 address already in use
        // → 崩溃重启循环（用户实测：关 TUN 内核反复重启）。故这里盯端口这个 ground truth：仍被占就催 helper 再停，
        // 直到空出或到上限（v6 helper 的 stop 会按可执行路径把跟踪不到的 root 孤儿也一并扫掉）。
        if !useHelper {
            // 先停掉任何还占着 7890 的内核（root 经 helper 的 v6 sweep 按路径扫；用户态经 pkill）。
            if HelperManager.isInstalled { _ = await SailHelperClient.stopKernel() }
            await Task.detached(priority: .utility) { Self.killStrayKernels() }.value
            // 再等 7890 真正「可 bind」才 spawn。上个内核在 7890 上的连接被杀后进入 TIME_WAIT，没有 listener，
            // 光靠 connect 探测(portListening)看不到 → 误判端口空着、放内核去 bind → FATAL 反复重启（用户实测确认过）。
            // 故用与内核同条件的 bind 探测(portBindable)作 ground truth：bind 不上就静等（TIME_WAIT 最长 2×MSL≈30s 自解），
            // 期间不 spawn、不刷 FATAL、不计崩溃。普通重启时同条件 bind 能直接复用 TIME_WAIT 端口，不会空等。
            // 另要求端口上已无 listener：SO_REUSEADDR 下 0.0.0.0 与 127.0.0.1 可并存，切「允许局域网」时须等旧内核真退出。
            var waited = 0
            var port = SettingsStore.shared.mixedPort
            while waited < 140 {
                // 每轮重读：等待期间用户可能改了端口 / 局域网开关，而配置在等待结束后才生成
                port = SettingsStore.shared.mixedPort
                let p = port, lan = SettingsStore.shared.allowLan
                if await Task.detached(priority: .utility, operation: {
                    Self.portBindable(p, lan: lan) && !Self.portListening(p)
                }).value { break }
                if runState != .starting { return }
                waited += 1
                if waited == 1 || waited % 8 == 0 {
                    appendLogs([String(localized: "[启动] mixed 端口 \(port) 暂不可绑定（多为上个内核连接的 TIME_WAIT 残留，最长约 30s 自解），等待中…(\(waited))")])
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
            if waited >= 140 {
                appendLogs([String(localized: "[启动] ⚠️ 等了 \(waited) 轮 mixed 端口 \(port) 仍不可绑定，仍尝试启动（可能失败）。")])
            } else if waited > 0 {
                appendLogs([String(localized: "[启动] mixed 端口 \(port) 已可绑定（等了 \(waited) 轮），继续启动内核。")])
            }
        }

        do {
            // 整个启动只生成这一份配置，启动用它、事后比对也用它。启动期间设置又变了的话，
            // 排在后面的 restartIfConfigChanged 才能比出差异并补一次重启（重新生成来当基线会把差异掩盖掉）。
            // TUN 入站按上面定下的 useHelper 走：等待期间切了 TUN 也不能让用户态内核带上 tun 入站（无 root 必崩）。
            // 顺带过一遍内核校验：隔离坏节点和坏规则，其它问题直接报出原因，不必等内核反复崩溃。
            let (config, port) = try await checkedConfig(tun: useHelper)
            guard runState == .starting else { return }
            lastAppliedConfig = config
            if useHelper {
                // helper 模式：配置交给 root helper 起 sing-box（TUN 需要 root，本进程不持有内核进程）
                let data = try JSONSerialization.data(withJSONObject: config)
                let (ok, err) = await SailHelperClient.startKernel(config: String(decoding: data, as: UTF8.self))
                guard ok else {
                    let reason = err ?? String(localized: "helper 启动失败")
                    appendLogs([String(localized: "[TUN] helper 启动内核失败：\(reason)")])
                    throw KernelError.message(String(localized: "TUN 启动失败：\(reason)"))
                }
                // root/helper 模式下真正运行的是 /Library/Application Support/Sail/config.run.json。
                // 同步写一份用户可读副本，避免用户目录 config.run.json 停留在上一次用户态配置。
                try? writeRuntimeConfigCopy(config)
                ranViaHelper = true
                process = nil
                startedAt = Date()
                appendLogs([String(localized: "[TUN] 内核已由特权 helper 以 root 启动")])
                startHelperLogTail()   // tail root 内核日志
                startHelperWatch()     // 监测崩溃并自动重启（守护在 .running 才动作，启动窗口内空转）
            } else {
                ranViaHelper = false
                try writeRuntimeConfigCopy(config)
                let proc = Process()
                proc.executableURL = KernelPaths.binary
                proc.arguments = ["run", "-c", KernelPaths.runtimeConfig.path]
                let pipe = Pipe()
                proc.standardOutput = pipe
                proc.standardError = pipe
                let buffer = LineBuffer()
                pipe.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    // 空 = 内核已退出、管道读完：交出最后一行（常是 FATAL 原因）并解除回调
                    // 经 pipe 解除，让回调持有它到读完为止：process 置 nil 后没有别人持有，未读的日志会随它一起丢掉
                    if data.isEmpty { pipe.fileHandleForReading.readabilityHandler = nil }
                    let lines = data.isEmpty ? buffer.flush() : buffer.append(data)
                    guard !lines.isEmpty else { return }
                    Task { @MainActor in KernelRunner.shared.appendLogs(lines) }
                }
                proc.terminationHandler = { finished in
                    let code = finished.terminationStatus
                    let bySignal = finished.terminationReason == .uncaughtSignal
                    Task { @MainActor in KernelRunner.shared.handleTermination(code: code, bySignal: bySignal) }
                }
                do { try proc.run() } catch {
                    pipe.fileHandleForReading.readabilityHandler = nil
                    throw error
                }
                process = proc
                startedAt = Date()
            }

            // 等 clash_api 真正就绪再转入 .running：内核 bind 端口需时间，过早置 running 会让各处
            // 轮询（/traffic、/connections、/proxies）打向尚未监听的 clash_api 端口，刷一屏 connection refused
            // ——尤其更新订阅触发 restart() 时最明显。期间保持 .starting（isRunning=false），轮询自然不发。
            let ready = await waitForClashAPIReady()
            guard runState == .starting else { return }   // 期间崩溃/被停 → 已置 stopped/stopping，放弃转 running
            // helper 模式没有 terminationHandler：helper 只保证 spawn 成功，内核随后因坏配置秒退这里收不到通知。
            // 故没等到就绪时问一次 helper，确认已退出就走崩溃处理，别显示「运行中」还把系统代理指向死端口。
            // 还活着则照常转 running（可能只是启动慢）。
            if useHelper, !ready {
                let alive = await helperKernelAlive()
                guard runState == .starting else { return }
                if !alive { handleHelperCrash(); return }
            }
            activeMixedPort = port
            runState = .running

            // 系统代理开关开启则接管系统代理（与 TUN 独立，可共存）
            if SettingsStore.shared.systemProxyEnabled { syncSystemProxy() }
            TrafficMonitor.shared.start()
            RuleSetFiles.shared.sync()   // 经刚起来的内核下载自定义规则缺的规则集
        } catch {
            process = nil
            startedAt = nil
            ranViaHelper = false
            runState = .stopped
            startFailed = true
            errorMessage = String(localized: "启动失败：\(error.localizedDescription)")
            disableSystemProxyIfNeeded()
        }
    }

    /// 内核未在运行却仍开着系统代理 → OS 代理指向死端口会黑洞断网。保留开关状态（内核恢复后会自动重启代理），仅在 OS 层撤下。
    private func disableSystemProxyIfNeeded() {
        if SettingsStore.shared.systemProxyEnabled { syncSystemProxy() }
    }

    private var ownPorts: Set<Int> { [activeMixedPort, SettingsStore.shared.mixedPort] }

    private func logPasswordNotice(_ names: [String]) {
        appendLogs(names.map { String(localized: "[监测] ⚠️ 已还原「\($0)」原来的系统代理，但其密码无法读取，请到系统设置里重新填写") })
    }

    /// 网络变了（插上新网卡、启用某个网络服务等）：接管期间新出现的服务也要指向 Sail。
    func networkChanged() {
        networkTask?.cancel()
        networkTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))   // 切换网络会连着来好几次
            guard let self, !Task.isCancelled, SettingsStore.shared.systemProxyEnabled, self.isRunning else { return }
            self.syncSystemProxy(onlyNew: true)
        }
    }

    /// 让 OS 层的系统代理与当前状态一致：开关开启且内核在跑 → 指向实际监听端口，否则撤下。
    /// 逐个排队、**轮到执行时才读状态**：快速开关 / 启停交错时，最后一次总按最新状态落定，不会被先前排队的操作覆盖。
    /// 只在「开关变化」或「开关开着时内核起停」时调用，免得平白清掉用户自己或别的软件设的代理。
    @discardableResult
    func syncSystemProxy(onlyNew: Bool = false) -> Task<Void, Never> {
        let prev = systemProxyTask
        let task = Task { @MainActor in
            await prev?.value
            let on = SettingsStore.shared.systemProxyEnabled && self.isRunning
            let port = self.activeMixedPort, ports = self.ownPorts
            if onlyNew, !on { return }
            if on {
                self.systemProxyApplied = true
                SystemProxy.watchNetwork()
            }
            let needPassword = await Task.detached {
                if on { SystemProxy.enable(port: port, onlyNew: onlyNew); return [String]() }
                return SystemProxy.disable(ports: ports)
            }.value
            self.logPasswordNotice(needPassword)
            if !on { self.systemProxyApplied = false }
        }
        systemProxyTask = task
        return task
    }

    /// 最近一次 makeConfig 里因筛选条件没建成的机场分组。
    private var filterIssues: [String: ProxyTopology.FilterIssue] = [:]

    /// 生成配置并用 `sing-box check` 校验。坏节点换成占位、坏规则去掉后重来；别处的问题抛出内核给的原因。
    /// 校验本身跑不了则照常启动，不因校验工具的问题拦人。
    private func checkedConfig(tun: Bool) async throws -> (config: [String: Any], port: Int) {
        skippedRules = []
        var skippedCount = 0
        var retries = 0   // 防御：节点扫描 / 规则集修复正常各一两轮就收敛
        while true {
            // 前置代理坏了：其余节点都经过它，全部会失败，直接说明原因
            let store = SubscriptionStore.shared
            if let dialer = store.dialerNode(for: store.selectedSubscription), let reason = rejectedNodes[dialer.outboundJSON],
               SettingsStore.shared.routeMode != .direct {
                throw KernelError.message(String(localized: "前置节点「\(dialer.label)」不受内核支持：\(reason)"))
            }
            let config = makeConfig(tun: tun)
            let groupIssues = filterIssues
            let port = SettingsStore.shared.mixedPort
            let outcome = await ConfigCheck.run(config)
            var problem = Self.undefinedRuleSet(in: config)   // check 不查这一项，真正启动时才 FATAL
            if case .failed(let reason) = outcome {
                if let i = ConfigCheck.routeRuleIndex(in: reason) {
                    problem = ("route", i, reason)
                } else if let i = ConfigCheck.dnsRuleIndex(in: reason) {
                    problem = ("dns", i, reason)
                } else if retries < 20, Self.repairRuleSet(in: config, reason: reason) {
                    retries += 1
                    continue
                } else if retries < 20, await scanNodes(in: config, tun: tun) {
                    retries += 1
                    continue
                } else if !(tun && Self.isPermissionError(reason)) {
                    // TUN 内核以 root 运行，能读到当前用户读不了的文件（Mixin 引用的证书等），那类失败不作数
                    throw KernelError.message(String(localized: "配置校验失败：\(reason)"))
                }
            }
            guard let (section, index, reason) = problem else {
                try reportRejectedNodes()
                appendLogs(groupIssues.sorted { $0.key < $1.key }.map { name, issue in
                    issue == .noMatch
                        ? String(localized: "[启动] ⚠️ 分组「\(name)」的筛选条件没有匹配到节点，已跳过该组和指向它的规则")
                        : String(localized: "[启动] ⚠️ 分组「\(name)」的筛选条件无法使用，已跳过该组和指向它的规则")
                })
                if skippedCount > 0 {
                    errorMessage = String(localized: "已跳过 \(skippedCount) 条内核不接受的规则，详见日志")
                }
                return (config, port)
            }
            guard skippedCount < 200, let rules = (config[section] as? [String: Any])?["rules"] as? [[String: Any]],
                  rules.indices.contains(index), let key = Self.normalized(rules[index]),
                  skippedRules.insert(key).inserted else {   // 已经跳过却仍在 → 来自 Mixin，去不掉
                throw KernelError.message(String(localized: "配置校验失败：\(reason)"))
            }
            skippedCount += 1
            appendLogs([String(localized: "[启动] ⚠️ 已跳过内核不接受的规则 \(String(key.prefix(200)))：\(reason)")])
        }
    }

    nonisolated private static func isPermissionError(_ reason: String) -> Bool {
        reason.localizedCaseInsensitiveContains("permission denied")
    }

    /// 旧版本下载的订阅规则集文件可能含非法网段，内核会因此拒绝整份配置：就地清洗。文件有改动 → true。
    private static func repairRuleSet(in config: [String: Any], reason: String) -> Bool {
        guard let i = ConfigCheck.ruleSetIndex(in: reason),
              let sets = (config["route"] as? [String: Any])?["rule_set"] as? [[String: Any]], sets.indices.contains(i),
              sets[i]["format"] as? String == "source", let path = sets[i]["path"] as? String,
              path.hasPrefix(KernelPaths.supportDir.path + "/subrules/") else { return false }   // 只动自己生成的文件
        return ClashRuleImport.repairSource(URL(fileURLWithPath: path))
    }

    /// 找出第一条引用了未定义规则集的规则。
    private static func undefinedRuleSet(in config: [String: Any]) -> (section: String, index: Int, reason: String)? {
        let route = config["route"] as? [String: Any]
        let defined = Set((route?["rule_set"] as? [[String: Any]] ?? []).compactMap { $0["tag"] as? String })
        for section in ["route", "dns"] {
            let rules = (config[section] as? [String: Any])?["rules"] as? [[String: Any]] ?? []
            for (i, rule) in rules.enumerated() {
                if let missing = RuleStore.references(in: rule).ruleSets.subtracting(defined).sorted().first {
                    return (section, i, "rule-set not found: \(missing)")
                }
            }
        }
        return nil
    }

    /// 把配置里的节点出站单独过一遍内核，不接受的记入 rejectedNodes。其中有节点 → true（该重新生成配置）。
    private func scanNodes(in config: [String: Any], tun: Bool) async -> Bool {
        let outs = (config["outbounds"] as? [[String: Any]] ?? []).filter { $0["server"] != nil }
        let bad = await ConfigCheck.badOutbounds(outs).filter { !(tun && Self.isPermissionError($0.value)) }
        return rejectNodes(bad.map { (outs[$0.key], $0.value) })
    }

    /// 把与这些出站内容相同的节点记为不可用。一个都对不上（如出站来自 Mixin）→ false。
    /// 已被别处记过的也算对上：启动与测速会同时发现同一个坏节点，后到的一方同样要重新生成配置。
    func rejectNodes(_ bad: [(outbound: [String: Any], reason: String)]) -> Bool {
        guard !bad.isEmpty else { return false }
        var matched = false
        let byServer = Dictionary(grouping: bad) { $0.outbound["server"] as? String ?? "" }
        for node in SubscriptionStore.shared.allNodes {
            guard let candidates = byServer[node.server], let ob = node.outbound,
                  let hit = candidates.first(where: { ProxyTopology.sameOutbound(ob, $0.outbound) }) else { continue }
            rejectedNodes[node.outboundJSON] = hit.reason
            matched = true
        }
        return matched
    }

    /// 每次启动都把用到的订阅里不可用的节点写进日志；当前订阅一个能用的都不剩就报错。
    private func reportRejectedNodes() throws {
        let store = SubscriptionStore.shared
        let nodes = store.selectedSubscription?.nodes ?? []
        let extras = store.ruleTargetSubscriptions(excluding: store.selectedSubscription?.id)
        var seen = Set<String>()   // 前置节点可能被几个订阅共用，也可能本就在列表里
        let bad = (nodes + extras.flatMap { $0.nodes + [$0.dialer].compactMap { $0 } })
            .filter { rejectedNodes[$0.outboundJSON] != nil && seen.insert($0.outboundJSON).inserted }
        guard !bad.isEmpty else { return }
        appendLogs(bad.prefix(20).map {
            String(localized: "[启动] ⚠️ 节点「\($0.label)」不受内核支持，经过它的连接会失败：\(rejectedNodes[$0.outboundJSON] ?? "")")
        })
        if bad.count > 20 { appendLogs([String(localized: "[启动] ⚠️ 不受内核支持的节点共 \(bad.count) 个，其余从略")]) }
        if !nodes.isEmpty, nodes.allSatisfy({ rejectedNodes[$0.outboundJSON] != nil }), SettingsStore.shared.routeMode != .direct {
            throw KernelError.message(String(localized: "当前订阅的节点都不受内核支持，原因见日志"))
        }
    }

    /// 确保 TUN 特权 helper 可用（必要时弹管理员授权），返回能否以 TUN 启动。
    /// 开启 TUN 时由 SettingsStore 在停掉现有内核**之前**先调一次，startCore 里再调则多半直接通过。
    func prepareHelper(auto: Bool = false) async -> Bool {
        guard HelperManager.isInstalled else { return await HelperManager.install() }
        if auto { return true }   // 崩溃自动重启不弹授权打扰
        // plist 在位不等于 helper 活着（后台项被禁用、上次 bootstrap 失败）：连不上就重装
        var reachable = await SailHelperClient.ping()
        if !reachable {
            try? await Task.sleep(for: .milliseconds(500))
            reachable = await SailHelperClient.ping()
        }
        if !reachable { return await HelperManager.install() }
        // helper / root 内核过期检查每个会话只做一次：避免每次切订阅/切节点的 restart 都弹管理员授权。
        if !helperStaleChecked {
            helperStaleChecked = true
            if await HelperManager.isStale() {
                _ = await HelperManager.install()          // 重装 helper 顺带把内置内核刷到 root（用户拒绝则继续用旧的）
                return await SailHelperClient.ping()
            } else if await HelperManager.kernelNeedsSync() {
                _ = await HelperManager.syncBundledKernel() // helper 没过期但 root 内核比内置旧：随新版刷到 root
            }
        }
        return true
    }

    /// 端口是否可供内核监听（没被占用、无需特权）。当前内核自己正用的端口视为可用。
    func isPortAvailable(_ port: Int) -> Bool {
        if port == activeMixedPort, runState != .stopped { return true }
        return Self.portBindable(port, lan: SettingsStore.shared.allowLan) && !Self.portListening(port)
    }

    /// 问 helper 内核是否还活着；隔 0.5s 连问两次都否才算退出，避免偶发 IPC 抖动误判。
    private func helperKernelAlive() async -> Bool {
        if await SailHelperClient.kernelRunning() { return true }
        try? await Task.sleep(for: .milliseconds(500))
        return await SailHelperClient.kernelRunning()
    }

    /// clash_api 端口是否已开始监听。用裸 TCP `connect()` 探测，**不走 URLSession**：
    /// 对未监听端口发 URLSession 请求会触发 CFNetwork 一整套 `nw_connection ... -1004` stderr 噪声，
    /// 而裸 socket 连接被拒只是个 errno，安静。内核进程起来到 bind 端口之间有几百 ms 延迟，故需轮询等待。
    nonisolated static func portListening(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(truncatingIfNeeded: port).bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let r = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return r == 0
    }

    /// 端口现在能否真正 bind。必须与 sing-box **同条件**：Go 的 net 库默认给监听 socket 设 SO_REUSEADDR
    /// （1.14.7 实测：旧内核留下 TIME_WAIT 时新内核可立即绑定），这里不设就会在每次普通重启时白等约 30s。
    /// 仍能检出内核真绑不上的情况（端口有 listener、他人 uid 残留等），比 `portListening`(connect 探测) 更准。
    /// listen 地址要和内核一致（allowLan→0.0.0.0，否则 127.0.0.1），否则 0.0.0.0 与 127.0.0.1 的占用判断会偏。
    nonisolated private static func portBindable(_ port: Int, lan: Bool) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(truncatingIfNeeded: port).bigEndian)
        addr.sin_addr.s_addr = inet_addr(lan ? "0.0.0.0" : "127.0.0.1")
        let r = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return r == 0
    }

    /// 轮询等待 clash_api 就绪（最多 ~4s），返回是否就绪。期间内核崩溃/被停（runState 转出 .starting）即放弃。
    private func waitForClashAPIReady() async -> Bool {
        let port = TrafficMonitor.apiPort
        for _ in 0..<27 {
            if runState != .starting { return false }
            if await Task.detached(priority: .utility, operation: { Self.portListening(port) }).value { return true }
            try? await Task.sleep(for: .milliseconds(150))
        }
        return false
    }

    /// 从 app 包内置的二进制把内核播种 / 刷新到工作目录（离线可用）。
    /// 内核不在 App 内联网更新，改为「随新版 App 内置的二进制」分发：同一 App 版本只播种一次，
    /// App 版本一变（升级/降级）就用内置副本覆盖刷新，保证用户态内核始终 = 当前 App 内置的那份。
    /// 读不出内置二进制时不动已装内核（dev 构建漏跑 fetch-kernel.sh 不至于把内核误删）。
    nonisolated static func seedKernelFromBundleIfNeeded() {
        guard let bundled = Bundle.main.url(forResource: "sing-box", withExtension: nil) else { return }
        let dest = KernelPaths.binary
        let exists = FileManager.default.fileExists(atPath: dest.path)

        // 用 App 版本号当「内核可能变了」的廉价信号（内核只随发版变），免得每次重启都跑两次 `version` 子进程比对。
        let appVer = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let key = "seededKernelAppVersion"
        if exists, UserDefaults.standard.string(forKey: key) == appVer { return }

        do {
            try FileManager.default.createDirectory(at: KernelPaths.kernelDir, withIntermediateDirectories: true)
            // 先拷到旁边再改名顶替：拷贝失败（磁盘满等）时旧内核还在。即便有孤儿在跑也只是换掉目录项、不影响其退出
            let tmp = KernelPaths.kernelDir.appendingPathComponent("sing-box.new")
            try? FileManager.default.removeItem(at: tmp)
            defer { try? FileManager.default.removeItem(at: tmp) }
            try FileManager.default.copyItem(at: bundled, to: tmp)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmp.path)
            guard rename(tmp.path, dest.path) == 0 else { return }
            UserDefaults.standard.set(appVer, forKey: key)
        } catch {
            // 尽力而为：失败则保留旧内核（若有）
        }
    }

    /// 杀掉残留的用户态主内核进程（清理孤儿）。helper 模式的 root 内核不在此列（由 helper 自己停）。
    /// 按运行配置路径匹配而非二进制路径：测速临时实例跑的是 sail-latency-*.json，不能误杀。
    nonisolated private static func killStrayKernels() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        p.arguments = ["-f", KernelPaths.runtimeConfig.path]
        p.standardOutput = Pipe()
        p.standardError = Pipe()
        do { try p.run() } catch { return }
        p.waitUntilExit()
        // pkill 后给系统一点时间释放端口
        usleep(200_000)
    }

    private func stopCore() async {
        autoRestartTask?.cancel(); autoRestartTask = nil   // 用户主动停止，取消待重启
        helperWatchTask?.cancel(); helperWatchTask = nil   // 停监测，避免把主动停止误判为崩溃
        helperLogTask?.cancel(); helperLogTask = nil
        crashCount = 0
        // helper 模式：内核是 root 起的，本进程不持有 Process，交给 helper 停（否则 guard 直接 return → 内核残留）
        if ranViaHelper {
            guard runState == .running || runState == .starting else { return }
            runState = .stopping
            _ = await SailHelperClient.stopKernel()
            ranViaHelper = false
            startedAt = nil
            runState = .stopped
            TrafficMonitor.shared.stop()
            disableSystemProxyIfNeeded()
            return
        }
        guard let proc = process, runState == .running || runState == .starting else { return }
        runState = .stopping
        proc.terminate() // SIGTERM，sing-box 会优雅退出

        // 最多等 3 秒，仍未退出则强杀
        for _ in 0..<30 {
            if !proc.isRunning { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        if proc.isRunning {
            kill(proc.processIdentifier, SIGKILL)
        }
        // 最终状态由 terminationHandler 落定
    }

    /// 仅当「现在生成的配置」与「正在运行的配置」不同才重启；相同则原地不动。
    /// 用于订阅更新 / 切换订阅等场景：很多更新其实没改动节点或规则，无谓重启只会徒增断流与噪声。
    /// 整段走串行化：判定与重启之间不被别的生命周期操作插入。
    /// **调用方不要在外面先判 `isRunning`**：内核正在启动时那样会直接丢掉这次改动；这里会排到启动完成后再比对。
    func restartIfConfigChanged() async {
        await serialized {
            // 没在跑但上次是启动失败：改端口 / 改 Mixin / 换订阅往往正是在修它，配置变了就再试一次
            guard self.isRunning || (self.runState == .stopped && self.startFailed) else { return }
            if let now = Self.normalized(self.makeConfig()), now == self.lastAppliedConfig.flatMap(Self.normalized) {
                self.appendLogs([String(localized: "配置无变化，跳过重启")])
                return
            }
            await self.restartCore()
        }
    }

    /// 分组已在运行中的内核里热切成功：同步到比对基线，免得下次「配置有无变化」把它当成改动而白白重启。
    func noteHotSwitch(group: String, member: String) {
        guard var config = lastAppliedConfig, var outs = config["outbounds"] as? [[String: Any]],
              let i = outs.firstIndex(where: { $0["tag"] as? String == group && $0["type"] as? String == "selector" }),
              // Mixin 自带 outbounds 时选择进不了配置：以实际会生成的为准，否则基线反而对不上
              let now = (makeConfig()["outbounds"] as? [[String: Any]])?.first(where: { $0["tag"] as? String == group }),
              now["default"] as? String == member else { return }
        outs[i]["default"] = member
        config["outbounds"] = outs
        lastAppliedConfig = config
    }

    /// 配置的归一化 JSON（键排序，保证同一份配置每次序列化结果一致，可直接字符串比对）。
    private static func normalized(_ config: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// 应用退出时同步收尾，避免遗留孤儿进程（不能 await）。
    /// 必须等内核真正退出：root 的 TUN 实例若成孤儿会继续占用路由表 → 整机断网。
    /// applicationWillTerminate 允许同步阻塞（系统给约 5s），故这里轮询等待 + 超时强杀。
    nonisolated func terminateForAppExit() {
        // terminationHandler 触发的状态更新此刻已无意义，尽力发送终止信号即可
        MainActor.assumeIsolated {
            // 先释放系统代理，避免退出后用户断网。开关已关但撤下操作还没执行完就退出的情况也要兜住。
            if SettingsStore.shared.systemProxyEnabled || systemProxyApplied {
                SystemProxy.disable(ports: ownPorts, final: true)
            }
            // helper 模式：同步停掉 root 起的内核，否则退出后残留 root TUN 占路由表 → 整机断网
            if ranViaHelper {
                SailHelperClient.stopKernelSync()
                return
            }
            guard let proc = process, proc.isRunning else { return }
            proc.terminate() // SIGTERM，sing-box 优雅退出
            // 最多等 ~3s，仍未退出则强杀并回收，确保进程在 app 退出前确实终止
            for _ in 0..<30 {
                if !proc.isRunning { break }
                usleep(100_000)
            }
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
                proc.waitUntilExit()
            }
        }
    }

    // MARK: 内部

    private func handleTermination(code: Int32, bySignal: Bool) {
        let wasStopping = (runState == .stopping)
        let uptime = startedAt.map { Date().timeIntervalSince($0) } ?? 0
        // 日志管道的读回调由它自己读到结尾时解除（见 startCore）；这里解除会丢掉还没读完的最后几行
        process = nil
        startedAt = nil
        runState = .stopped
        TrafficMonitor.shared.stop()

        // 用户主动停止：清零计数，不重启，撤系统代理
        if wasStopping {
            crashCount = 0
            disableSystemProxyIfNeeded()
            return
        }

        // 异常退出。曾健康运行过（>30s）视作偶发崩溃，重置计数；瞬间退出多为坏配置，计数累加触顶。
        if uptime > 30 { crashCount = 0 }
        let why = bySignal ? String(localized: "内核被信号终止") : String(localized: "内核异常退出（code \(code)）")

        if crashCount < Self.maxAutoRestarts {
            crashCount += 1
            let delay = Double(crashCount)   // 1s / 2s / 3s 退避
            errorMessage = String(localized: "\(why)，\(Int(delay)) 秒后自动重启（第 \(crashCount) 次）…")
            // 重启期间不动系统代理：新内核会绑定同一端口，恢复后代理自然复通（避免反复开关代理）
            autoRestartTask?.cancel()
            autoRestartTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard let self, !Task.isCancelled, self.runState == .stopped else { return }
                await self.start(auto: true)
            }
        } else {
            // 连续多次崩溃：放弃自动重启，撤系统代理兜底防黑洞
            startFailed = true
            errorMessage = String(localized: "\(why)。已连续 \(crashCount) 次异常退出，停止自动重启——请检查节点配置或查看日志。")
            disableSystemProxyIfNeeded()
        }
    }

    /// 把字节流切成完整的行再解码：一次读到的块可能断在某个汉字中间，整块解码会失败、把日志丢掉。只在单一回调 / 任务里用。
    nonisolated private final class LineBuffer: @unchecked Sendable {
        private var data = Data()

        func append(_ chunk: Data) -> [String] {
            data.append(chunk)
            guard let end = data.lastIndex(of: 0x0A) else { return data.count > 1 << 20 ? flush() : [] }
            let text = String(decoding: data[...end], as: UTF8.self)
            data = Data(data[data.index(after: end)...])
            return text.split(whereSeparator: \.isNewline).map(String.init)
        }

        func flush() -> [String] {
            defer { data = Data() }
            return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init)
        }
    }

    // MARK: helper 模式：崩溃监测 + 日志 tail

    /// 轮询 helper 内核存活；连续两次探测失败（约 6s）才判崩溃，避免偶发 IPC 抖动误杀。
    private func startHelperWatch() {
        helperWatchTask?.cancel()
        helperWatchTask = Task { [weak self] in
            var misses = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard let self, !Task.isCancelled else { return }
                guard self.ranViaHelper, self.runState == .running else { misses = 0; continue }
                let alive = await SailHelperClient.kernelRunning()
                // await 期间状态可能变化（用户停/切节点），复核后再判定
                guard !Task.isCancelled, self.ranViaHelper, self.runState == .running else { misses = 0; continue }
                if alive { misses = 0; continue }
                misses += 1
                if misses >= 2 { self.handleHelperCrash(); return }
            }
        }
    }

    /// helper 内核崩溃处理：复用直跑模式的限次退避自动重启逻辑。
    private func handleHelperCrash() {
        // .starting：启动后没等到就绪、且 helper 报告内核已退出（见 startCore）
        guard ranViaHelper, runState == .running || runState == .starting else { return }
        appendLogs([String(localized: "[监测] 连续探测失败，判定 TUN(root) 内核已退出 → 进入自动重启（注意：若此时是误判，root 内核其实还活着，会与随后启动的内核抢 7890）")])
        let uptime = startedAt.map { Date().timeIntervalSince($0) } ?? 0
        ranViaHelper = false
        startedAt = nil
        runState = .stopped
        TrafficMonitor.shared.stop()
        helperLogTask?.cancel(); helperLogTask = nil
        helperWatchTask?.cancel(); helperWatchTask = nil   // 由 startCore 调来时 watch 还在循环，须取消，免得重启后有两个

        if uptime > 30 { crashCount = 0 }   // 健康跑过 30s 视作偶发，重置计数
        let why = String(localized: "TUN 内核异常退出")
        if crashCount < Self.maxAutoRestarts {
            crashCount += 1
            let delay = Double(crashCount)
            errorMessage = String(localized: "\(why)，\(Int(delay)) 秒后自动重启（第 \(crashCount) 次）…")
            autoRestartTask?.cancel()
            autoRestartTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard let self, !Task.isCancelled, self.runState == .stopped else { return }
                await self.start(auto: true)
            }
        } else {
            startFailed = true
            errorMessage = String(localized: "\(why)。已连续 \(crashCount) 次异常退出，停止自动重启——请检查节点配置或查看日志。")
            disableSystemProxyIfNeeded()
        }
    }

    /// tail helper 写的内核日志文件，增量并入 app 日志页（root 写、0644，用户可读）。
    private func startHelperLogTail() {
        helperLogTask?.cancel()
        let path = HelperManager.kernelLog
        helperLogTask = Task { [weak self] in
            var offset: UInt64 = 0
            var first = true
            let buffer = LineBuffer()
            while !Task.isCancelled {
                if !first { try? await Task.sleep(for: .seconds(1)) }
                first = false
                guard let self, !Task.isCancelled, self.ranViaHelper else { return }
                guard let fh = FileHandle(forReadingAtPath: path) else { continue }
                defer { try? fh.close() }
                let size = (try? fh.seekToEnd()) ?? 0
                var lines: [String] = []
                if size < offset { lines = buffer.flush(); offset = 0 }   // 新内核 O_TRUNC 截断 → 重读
                if size > offset {
                    try? fh.seek(toOffset: offset)
                    let data = (try? fh.readToEnd()) ?? Data()
                    offset += UInt64(data.count)   // 按实际读到的算：取大小之后又追加的也读进来了
                    lines += buffer.append(data)
                } else {
                    lines += buffer.flush()   // 没有新内容了：不完整的末行也交出来
                }
                if !lines.isEmpty { self.appendLogs(lines.map { HelperMessages.localizeLogLine($0) }) }
            }
        }
    }

    func clearLogs() {
        logLines.removeAll()
    }

    private func trimLogs() {
        if logLines.count > maxLogLines {
            logLines.removeFirst(logLines.count - maxLogLines)
        }
    }

    func appendLogs(_ lines: [String]) {
        // 保留原始 ANSI 颜色码，展示时由日志页解析上色；复制时再剥离
        // 每行带单调递增序号 id：跨 removeFirst（封顶裁剪）仍稳定，避免日志页用数组下标当 id 导致复用错位
        for line in lines {
            logLines.append(LogLine(id: logSeq, text: line))
            logSeq += 1
        }
        trimLogs()
    }

    /// 剥离 ANSI 颜色码（复制到剪贴板时用，避免带入转义序列）
    nonisolated static func stripANSI(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{001B}\\[[0-9;]*m", with: "", options: .regularExpression)
    }

    private func writeRuntimeConfigCopy(_ config: [String: Any]) throws {
        try FileManager.default.createDirectory(at: KernelPaths.supportDir, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted])
        try data.write(to: KernelPaths.runtimeConfig, options: .atomic)
        // 配置含 clash_api 的随机 secret，收紧为仅属主可读写，防本机其它进程读取后偷切节点/读流量
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: KernelPaths.runtimeConfig.path)
    }

    func exportConfigData(for subscription: Subscription) throws -> Data {
        let config = makeConfig(subscription: subscription,
                                overrides: ProxyGroupStore.shared.overrides(for: subscription.id),
                                applyMixin: true, forExport: true)
        return try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys])
    }

    private static let geositeCN = "https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-cn.srs"
    private static let geoipCN = "https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set/geoip-cn.srs"

    /// 生成运行配置：mixed 入站 + 出站 + 按模式路由。
    /// 出站永远是「每节点独立出站 + 分组（机场自带 proxy-groups 或合成的 Proxy/Auto）」，与路由模式解耦
    /// （见 ProxyTopology）。规则：国内/私网直连、其余走主选择器；全局：全部走主选择器；直连：全部直连。
    /// 未选订阅 / 无节点时一律直连。
    /// `tun`：是否带 tun 入站；nil = 按当前开关。
    private func makeConfig(applyMixin: Bool = true, tun: Bool? = nil) -> [String: Any] {
        makeConfig(subscription: SubscriptionStore.shared.selectedSubscription,
                   overrides: ProxyGroupStore.shared.overrides,
                   applyMixin: applyMixin,
                   tun: tun)
    }

    private func makeConfig(subscription: Subscription?,
                            overrides: [String: String],
                            applyMixin: Bool,
                            tun: Bool? = nil,
                            forExport: Bool = false) -> [String: Any] {
        let settings = SettingsStore.shared
        let listen = settings.allowLan ? "0.0.0.0" : "127.0.0.1"

        let mode = settings.routeMode
        let isTun = tun ?? settings.tunEnabled

        // 订阅自带规则/分组（已转换落盘）。分组与路由模式解耦：只要开了导入且有 route.json 就读；
        // 其中 groups 永远用于建组，rules/ruleSet 仅在规则模式下用于分流。
        let imported = settings.importSubscriptionRules
            ? subscription.flatMap {
                ClashRuleImport.importedRoute(dir: SubscriptionStore.subrulesDir($0.id))
              }
            : nil
        let hasAirportGroups = !(imported?.groups.isEmpty ?? true)

        // 出站：永远是「每节点独立出站 + 分组」。机场自带 proxy-groups 则用其原组（主选择器 = MATCH 去向组）；
        // 否则合成 Proxy(selector) + Auto(urltest)，主选择器 = Proxy（见 ProxyTopology）。
        let nodes = subscription?.nodes ?? []
        let topo = ProxyTopology.build(
            nodes: nodes,
            importedGroups: hasAirportGroups ? imported!.groups : [],
            importedFinal: hasAirportGroups ? imported!.final : nil,
            overrides: overrides,
            dialer: SubscriptionStore.shared.dialerNode(for: subscription),
            extras: SubscriptionStore.shared.ruleTargetSubscriptions(excluding: subscription?.id),
            currentSubscriptionID: subscription?.id,
            rejected: Set(rejectedNodes.keys),
            healthCheckURL: settings.latencyTestURL)
        var outbounds = topo.outbounds
        outbounds.append(["type": "direct", "tag": "direct"])
        let validOutboundTags = Set(outbounds.compactMap { $0["tag"] as? String })
        let hasProxy = topo.hasNodes
        filterIssues = topo.filterIssues
        let proxyTag = topo.master   // 路由 / DNS 里「走代理」指向的主选择器 tag（无节点时为 "direct"）
        func validImportedRules(_ rules: [[String: Any]]) -> [[String: Any]] {
            rules.compactMap { rule in
                guard let outbound = rule["outbound"] as? String else { return rule }
                return validOutboundTags.contains(outbound) ? rule : nil
            }
        }
        func validFinal(_ final: String?) -> String {
            guard let final, validOutboundTags.contains(final) else { return proxyTag }
            return final
        }

        // 路由
        var route: [String: Any] = ["auto_detect_interface": isTun ? settings.tun.autoDetectInterface : true]

        if !hasProxy || mode == .direct {
            route["rules"] = [["action": "sniff"]]
            route["final"] = "direct"
        } else if mode == .global {
            route["rules"] = [["action": "sniff"]]
            route["final"] = proxyTag
        } else if hasAirportGroups, let imported {
            // 订阅自带规则（已转换落盘）：用它替代内置 geosite-cn/geoip-cn 分流，去向指向真实组。
            // 私网仍先直连；用户手填规则随后注入在最前（优先级最高）。
            route["rules"] = [["action": "sniff"], ["ip_is_private": true, "outbound": "direct"]] + validImportedRules(imported.rules)
            route["rule_set"] = imported.ruleSet.map { set -> [String: Any] in
                // 本地已有该 geo 的 .srs（geoip-cn/geosite-cn/ads 等）→ 改用 local，避免启动时经
                // 尚未就绪的代理远程下载 → rule-set init 超时让 sing-box FATAL、内核起不来（典型 bootstrap 死锁）。
                if (set["type"] as? String) == "remote", let tag = set["tag"] as? String,
                   let local = GeoData.localRuleSet(tag) {
                    return ["type": "local", "tag": tag, "format": "binary", "path": local.path]
                }
                // 其余远程：转换时写死的 "proxy" download_detour 此出站不存在 → 改指真实主选择器。
                guard (set["download_detour"] as? String) == "proxy" else { return set }
                var s = set; s["download_detour"] = proxyTag; return s
            }
            route["final"] = validFinal(imported.final)
        } else { // 规则分流（内置 geosite-cn/geoip-cn，去向 = 主选择器）
            route["rules"] = [
                ["action": "sniff"],
                ["ip_is_private": true, "outbound": "direct"],
                ["rule_set": ["geosite-cn", "geoip-cn"], "outbound": "direct"],
            ]
            // 已手动下载到本地则用 local（启动快、可离线）；否则远程拉取（经代理）
            if GeoData.hasLocal {
                route["rule_set"] = [
                    ["type": "local", "tag": "geosite-cn", "format": "binary", "path": GeoData.geositePath.path],
                    ["type": "local", "tag": "geoip-cn", "format": "binary", "path": GeoData.geoipPath.path],
                ]
            } else {
                route["rule_set"] = [
                    ["type": "remote", "tag": "geosite-cn", "format": "binary",
                     "url": Self.geositeCN, "download_detour": proxyTag],
                    ["type": "remote", "tag": "geoip-cn", "format": "binary",
                     "url": Self.geoipCN, "download_detour": proxyTag],
                ]
            }
            route["final"] = proxyTag
        }

        // 入站：mixed 始终在（本地端口）；TUN 模式再加一个 tun 网卡（按用户配置）
        var inbounds: [[String: Any]] = [
            ["type": "mixed", "tag": "mixed-in", "listen": listen, "listen_port": settings.mixedPort],
        ]
        if isTun {
            let t = settings.tun
            // TUN 仅默认通告 IPv4 地址；IPv6 地址只在用户启用 IPv6（DNS 非 ipv4_only）时才加。
            // 否则 macOS 会把 IPv6 流量塞进 TUN，而本应用默认无 IPv6 出口 → 既「连上无数据」，
            // 还会让发往 TUN 自身 ULA 网关的 UDP 命中 ip_is_private 判直连而回环 TUN，导致 CPU 空转、上传虚高。
            var tunAddress = ["172.18.0.1/30"]
            if settings.dnsStrategy != "ipv4_only" { tunAddress.append("fdfe:dcba:9876::1/126") }
            var tunIn: [String: Any] = [
                "type": "tun",
                "tag": "tun-in",
                "address": tunAddress,
                "auto_route": t.autoRoute,
                "strict_route": t.strictRoute,
                "stack": t.stack,
                "mtu": t.mtu,
            ]
            if TUNConfig.isValidInterfaceName(t.interfaceName) { tunIn["interface_name"] = t.interfaceName }
            let cidrs = t.excludeCIDR.compactMap(CIDR.normalized)   // 内核只认带前缀的写法，旧设置里可能存有裸 IP
            if !cidrs.isEmpty { tunIn["route_exclude_address"] = cidrs }
            // sing-box 1.14 起 auto_route 时 dns_mode 默认 hijack：自动把 TUN 设为网卡 DNS 并劫持其 53 端口。
            // 用户关闭「DNS 劫持」时须显式 disabled，否则开关失效（DNS 仍被内核接管）。开启时沿用默认 hijack，
            // 与下方 route 的 hijack-dns 规则互补。
            if !t.dnsHijack { tunIn["dns_mode"] = "disabled" }
            inbounds.append(tunIn)
        }

        var config: [String: Any] = [
            "log": ["level": settings.kernelLogLevel.rawValue, "timestamp": true],
            "inbounds": inbounds,
            "outbounds": outbounds,
            "route": route,
            "experimental": [
                "clash_api": ClashAPI.config(port: TrafficMonitor.apiPort)
            ],
        ]

        // DNS 解析策略：sing-box 全局配置，所有模式生效（默认 ipv4_only）。
        // TUN 通告 IPv6 后 macOS 会优先走 IPv6，但直连/代理常无可用 IPv6 出口 →
        // 连上却无数据；ipv4_only 只给 IPv4 可规避，需要 IPv6 的用户可改 prefer_*。
        // TUN + DNS 劫持下「系统 DNS」会回环：sing-box 1.14 起 auto_route 默认 dns_mode=hijack，
        // 把 TUN 设成网卡 DNS；type:local 走系统解析器 → 查询又进 TUN 被劫持 → 回到内核自己，
        // 节点域名 / 国内域名全部解析失败，开 TUN 即断网。此时把「系统 DNS」换成按 IP 直连的
        // 阿里 UDP（223.5.5.5，不依赖任何域名解析，内核出站绑物理网卡不进 TUN）。
        let dnsLoopsBack = isTun && settings.tun.dnsHijack
        func effective(_ p: DNSProvider) -> DNSProvider { (dnsLoopsBack && p == .system) ? .alidnsUdp : p }
        let bootstrapProvider = effective(settings.bootstrapDNSProvider)
        let remoteProvider = effective(settings.remoteDNSProvider)

        var dnsServers: [[String: Any]] = []
        if bootstrapProvider == .system {
            dnsServers.append(["tag": "bootstrap", "type": "local"])
        } else {
            // 引导 DNS 只允许系统/UDP（isBootstrapSafe），按 IP 直连，无需再给它配 domain_resolver
            dnsServers.append(bootstrapProvider.server(tag: "bootstrap", domainResolver: nil))
        }
        // 远程 DNS 有代理节点时一律经主选择器出站（不分 TUN / 系统代理），避免海外域名直连查询被污染、泄漏；
        // 直连模式不走代理（此时 final 为 direct-dns，remote-dns 本也不用）。系统 DNS(type:local) 不支持 detour。
        let remoteDetour = (hasProxy && mode != .direct && remoteProvider != .system) ? proxyTag : nil
        dnsServers.append(remoteProvider.server(tag: "remote-dns", detour: remoteDetour))
        dnsServers.append(effective(settings.directDNSProvider).server(tag: "direct-dns"))

        var dnsRules: [[String: Any]] = []
        for (index, rule) in settings.domainDNSRules.enumerated() {
            let tag = "domain-rule-dns-\(index + 1)"
            dnsServers.append(effective(rule.provider).server(tag: tag))
            dnsRules.append(["domain_regex": rule.regexes, "server": tag])
        }

        var dns: [String: Any] = [
            "strategy": settings.dnsStrategy,
            "servers": dnsServers,
            "final": (!hasProxy || mode == .direct) ? "direct-dns" : "remote-dns",
        ]
        route["default_domain_resolver"] = "bootstrap"
        config["route"] = route

        // TUN + DNS 劫持：拦截 DNS 并经代理/直连分流解析，避免泄漏
        if isTun, settings.tun.dnsHijack {
            var rules = (route["rules"] as? [[String: Any]]) ?? []
            // hijack-dns 必须在 sniff 之后：protocol:dns 要靠 sniff 先嗅探出来，
            // 否则规则匹配不到、DNS 不会被劫持（app 直接用自带 DNS 拿到 AAAA）。
            rules.insert(["protocol": "dns", "action": "hijack-dns"], at: min(1, rules.count))
            route["rules"] = rules
            route["default_domain_resolver"] = "bootstrap" // 解析节点域名走本地 bootstrap，避免鸡生蛋
            config["route"] = route
            dns["final"] = (!hasProxy || mode == .direct) ? "direct-dns" : "remote-dns"

            // DNS 分流（关键）：让国内域名走 direct-dns 解析。否则所有 DNS 都
            // 兜底经代理的海外 remote-dns —— 国内域名既白花一次 ~200ms 海外往返，又被解析成海外
            // CDN IP，再被路由判直连 → 直连一个绕远路的海外 IP，连接页显示「直连」却很慢。
            // 用 app 内置的 geosite-cn（齐全的中国域名表）专给 DNS 判定，与路由分流的 rule_set 解耦：
            // 不管订阅自带规则用什么组名分流（机场导入分支常是 sub-chinamaxdomain 等），只要域名属
            // 中国，解析就走国内 DNS。route.rule_set 缺 geosite-cn（导入分支）则补一个 local 定义供引用。
            if hasProxy, let geositeCN = GeoData.localRuleSet("geosite-cn") {
                var sets = (route["rule_set"] as? [[String: Any]]) ?? []
                if !sets.contains(where: { ($0["tag"] as? String) == "geosite-cn" }) {
                    sets.append(["type": "local", "tag": "geosite-cn", "format": "binary", "path": geositeCN.path])
                    route["rule_set"] = sets
                }
                dnsRules.append(["rule_set": ["geosite-cn"], "server": "direct-dns"])
            }
        }
        if !dnsRules.isEmpty { dns["rules"] = dnsRules }
        config["dns"] = dns

        // 注入用户自定义规则：放在 sniff/hijack-dns 之后、内置分流之前，优先级最高。
        // 「走代理」去向 = 主选择器 tag（proxyTag），无节点时传 nil 跳过。
        let ruleProxyTag = hasProxy ? proxyTag : nil
        let extraSets = RuleStore.shared.ruleSetDefinitions(remoteVia: forExport ? proxyTag : nil)
        // 引用了还没下载好的规则集的用户规则先不生效。不能靠占位「永不命中」：带 invert 的会反过来命中全部流量
        let definedSets = Set((route["rule_set"] as? [[String: Any]] ?? []).compactMap { $0["tag"] as? String })
        let pendingSets = Set(extraSets.filter(RuleStore.isPending).compactMap { $0["tag"] as? String }).subtracting(definedSets)
        // 只在规则模式生效：全局 = 全部走代理，直连 = 全部直连，与 Clash 一致
        let userRules = mode != .rule ? [] : RuleStore.shared.singBoxRules(proxyTag: ruleProxyTag, validOutboundTags: validOutboundTags,
                                                      subscriptionTags: topo.subscriptionTags)
            .filter { RuleStore.references(in: $0).ruleSets.isDisjoint(with: pendingSets) }
        if !userRules.isEmpty {
            var rules = (route["rules"] as? [[String: Any]]) ?? []
            let prefix = rules.prefix {
                ($0["action"] as? String).map { $0 == "sniff" || $0 == "hijack-dns" } ?? false
            }.count
            rules.insert(contentsOf: userRules, at: prefix)
            route["rules"] = rules
        }
        // geo 分类 + 用户规则集 URL：已下载好的本地文件，合并进 route.rule_set（按 tag 去重）
        if !extraSets.isEmpty {
            var sets = (route["rule_set"] as? [[String: Any]]) ?? []
            var tags = Set(sets.compactMap { $0["tag"] as? String })
            for s in extraSets where tags.insert(s["tag"] as? String ?? "").inserted {
                sets.append(s)
            }
            route["rule_set"] = sets
        }

        // sing-box 1.14：remote rule_set 的 `download_detour` 已废弃（1.16 移除）→ 统一迁移为内联 `http_client.detour`。
        // 放在所有 rule_set 汇总之后做一次，覆盖内置 geo、订阅导入、用户规则集各来源。
        if let sets = route["rule_set"] as? [[String: Any]] {
            route["rule_set"] = sets.map(Self.migrateDownloadDetour)
        }

        // 进程解析开关：sing-box 仅当路由里存在「进程匹配」条件时，才会逐连接解析进程名。
        // 加一条永不命中的哨兵规则（无进程叫这名），只为打开解析，让流量页「应用」维度有数据；
        // 放最后且 action 为 route→direct，永不命中故不影响实际分流。
        var withProbe = (route["rules"] as? [[String: Any]]) ?? []
        withProbe.append(["process_name": ["sail-enable-process-resolve"], "action": "route", "outbound": "direct"])
        // 下载规则集的入站：放在所有规则最前面，不受分流模式和用户规则影响
        if hasProxy, !forExport, !extraSets.isEmpty {
            config["inbounds"] = inbounds + [["type": "mixed", "tag": Self.fetchInboundTag, "listen": "127.0.0.1", "listen_port": Self.fetchPort]]
            withProbe.insert(["inbound": [Self.fetchInboundTag], "action": "route", "outbound": proxyTag], at: 0)
        }
        route["rules"] = withProbe

        config["route"] = route

        // 最后一步：用户 Mixin 深合并覆盖（启用时）。放在最后，可覆盖以上任意生成字段。
        // 启动校验时判定内核不接受的规则（见 checkedConfig）
        if !skippedRules.isEmpty {
            for section in ["route", "dns"] {
                guard var part = config[section] as? [String: Any], let rules = part["rules"] as? [[String: Any]] else { continue }
                part["rules"] = rules.filter { rule in Self.normalized(rule).map { !skippedRules.contains($0) } ?? true }
                config[section] = part
            }
        }
        return applyMixin ? MixinStore.shared.apply(to: config) : config
    }

    /// `download_detour: X` → `http_client: {detour: X}`（已有 http_client 则保留、只去掉旧字段）。
    nonisolated static func migrateDownloadDetour(_ set: [String: Any]) -> [String: Any] {
        guard let detour = set["download_detour"] as? String else { return set }
        var s = set
        s.removeValue(forKey: "download_detour")
        if s["http_client"] == nil { s["http_client"] = ["detour": detour] }
        return s
    }

    /// 用「给定 Mixin 文本」合并后的配置跑一次 `sing-box check`；nil=通过，否则返回错误信息。
    /// 不依赖 enabled、不改运行状态——便于启用前先验，避免改坏配置后重启内核才发现起不来。
    func validateConfig(mixinText: String) async -> String? {
        var cfg = makeConfig(applyMixin: false)
        if let overlay = MixinStore.parseObject(mixinText) {
            cfg = MixinStore.deepMerge(cfg, overlay, overlayWins: MixinStore.shared.priority == .mixinWins)
        }
        guard JSONSerialization.isValidJSONObject(cfg) else { return String(localized: "生成配置失败") }
        guard FileManager.default.fileExists(atPath: KernelPaths.binary.path) else { return String(localized: "未安装内核，无法校验") }
        switch await ConfigCheck.run(cfg) {
        case .ok: return nil
        case .failed(let reason): return reason
        case .unavailable: return String(localized: "无法运行内核校验")
        }
    }
}
