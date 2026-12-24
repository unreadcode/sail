// Sail 特权 helper（LaunchDaemon 以 root 拉起）。
// 唯一职责：受控地以 root 起/停内置 sing-box，替代 setuid。绝不执行调用方传来的任意命令。
// 安全要点：
//  - UDS socket 落在 /var/run，chown 给「安装时记录的那个用户」、0600 → 仅该用户可连；
//  - 每个连接再用 getpeereid 复核调用方 uid；
//  - 只运行 root-only 路径下、且属主为 root 的 sing-box；配置由 helper 写到 root-only 路径（不读用户可写的）。
import Foundation
import os

let kHelperVersion = "9"   // helper 自身版本：改 helper 行为时 +1，app 据此判旧并自动重装（9：清洗前归一键名大小写，堵住 `log.OUTPUT` 之类绕过；停内核不再对已回收的 pid 补 SIGKILL）
let kSocketPath = "/var/run/com.unreadcode.Sail.helper.sock"
let kSupportDir = "/Library/Application Support/Sail"
let kSingBoxPath = kSupportDir + "/sing-box"      // root 所有的可信副本
let kConfigPath  = kSupportDir + "/config.run.json"
let kLogPath     = kSupportDir + "/kernel.log"    // 内核输出（0644，app 端 tail 读）
let kLogMaxBytes: Int64 = 5 << 20                 // 单文件超过 5MB 即轮转（rename 到 .1，重开新文件）

// 允许的调用方 uid，由 plist 的 --uid 传入
var allowedUID: uid_t = {
    let a = CommandLine.arguments
    if let i = a.firstIndex(of: "--uid"), i + 1 < a.count, let u = UInt32(a[i + 1]) { return u }
    return 0
}()

// 当前 sing-box 子进程 pid，用极短临界区的 unfair lock 保护：只在读/写的一瞬持锁，
// 绝不在 SIGTERM 等待等阻塞操作期间持锁 → 看门狗线程永不被命令执行(start/stop)阻塞。
let pidLock = OSAllocatedUnfairLock(initialState: pid_t(0))
func loadPID() -> pid_t { pidLock.withLock { $0 } }
func storePID(_ p: pid_t) { pidLock.withLock { $0 = p } }
/// 仅当当前值仍是 expected 时清零（避免把刚启动的新内核 pid 误清）。
func clearPID(ifEqual expected: pid_t) { pidLock.withLock { if $0 == expected { $0 = 0 } } }

func elog(_ s: String) { FileHandle.standardError.write(Data(("sail-helper: " + s + "\n").utf8)) }

func setCloseOnExec(_ fd: Int32, _ name: String) -> Bool {
    guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
        let e = errno
        elog("\(name) 设置 CLOEXEC 失败(errno=\(e), \(String(cString: strerror(e))))")
        return false
    }
    return true
}

/// 安装时记录的那个用户(allowedUID)是否仍有名为 "Sail" 的进程在跑。
/// 查询失败一律返回 true（保守：绝不因查询出错而误停用户正在用的内核）。
func isOwnerAlive() -> Bool {
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: allowedUID)]
    var size = 0
    guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return true }
    let stride = MemoryLayout<kinfo_proc>.stride
    var buf = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 1)
    var got = size + stride
    guard sysctl(&mib, 4, &buf, &got, nil, 0) == 0 else { return true }
    for i in 0..<(got / stride) {
        var p = buf[i].kp_proc
        let name = withUnsafePointer(to: &p.p_comm) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN) + 1) { String(cString: $0) }
        }
        if name == "Sail" { return true }
    }
    return false
}

/// 内核日志唯一写入者。sing-box 的 stdout/stderr 经管道汇到这里、由 helper 独占写入 kernel.log，
/// 因此轮转可安全地「rename + 重开自己的 fd」——不存在原来「两个写入者竞争截断」的 race。
final class LogWriter {
    static let shared = LogWriter()
    private struct State { var fd: Int32 = -1; var written: Int64 = 0 }
    private let lock = OSAllocatedUnfairLock(initialState: State())

    private func reopen(_ s: inout State, truncate: Bool) {
        if s.fd >= 0 { close(s.fd); s.fd = -1 }
        let flags = O_WRONLY | O_CREAT | O_APPEND | (truncate ? O_TRUNC : 0)
        let fd = open(kLogPath, flags, 0o644)
        guard fd >= 0 else { return }
        chmod(kLogPath, 0o644)   // app（安装者）需可读
        s.fd = fd
        var st = stat()
        s.written = truncate ? 0 : (stat(kLogPath, &st) == 0 ? st.st_size : 0)
    }

    /// 内核启动时调用：开一份全新（截断）日志。
    func reset() { lock.withLock { reopen(&$0, truncate: true) } }

    /// 追加一段内核输出；超过上限就轮转（rename 到 .1，重开新文件）。全程持锁串行，多个排空线程并存也安全。
    func append(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        lock.withLock { s in
            if s.fd < 0 { reopen(&s, truncate: false) }
            guard s.fd >= 0 else { return }
            bytes.withUnsafeBytes { _ = write(s.fd, $0.baseAddress, $0.count) }
            s.written += Int64(bytes.count)
            if s.written > kLogMaxBytes {
                close(s.fd); s.fd = -1
                rename(kLogPath, kLogPath + ".1")   // 覆盖旧 .1，仅留一份备份
                reopen(&s, truncate: true)
            }
        }
    }
}

// MARK: 起 / 停 sing-box（root）

func reapIfExited() {
    let pid = loadPID()
    guard pid > 0 else { return }
    var status: Int32 = 0
    if waitpid(pid, &status, WNOHANG) == pid { clearPID(ifEqual: pid) }
}

/// 兜底清理：扫掉所有正在运行 root 内核二进制(kSingBoxPath)的进程——含 helper 重装/重启/崩溃后被甩成孤儿、
/// pid 已不被本进程跟踪的那个（升级时 launchctl bootout 旧 helper，其起的 root 内核就会变孤儿继续占 7890，
/// 而新 helper loadPID()=0、pid-based stopSingBox 根本碰不到它 → 关 TUN 时用户态内核撞 7890 反复重启）。
/// 按可执行路径**全等**匹配，绝不误伤用户态内核（其路径带 /Users 前缀，不等于 kSingBoxPath）。
/// kill(p,0) 探活兼容「目标不是本进程子进程（孤儿）→ waitpid 无效」的情况。
func sweepStrayRootKernels() {
    let needed = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
    guard needed > 0 else { return }
    let cap = Int(needed) / MemoryLayout<pid_t>.stride + 16
    var pids = [pid_t](repeating: 0, count: cap)
    let got = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids, Int32(cap * MemoryLayout<pid_t>.stride))
    guard got > 0 else { return }
    let count = Int(got) / MemoryLayout<pid_t>.stride
    var pathBuf = [CChar](repeating: 0, count: 4096)   // = PROC_PIDPATHINFO_MAXSIZE(4*MAXPATHLEN)，该常量未导出到 Swift，用字面量
    for i in 0..<count {
        let p = pids[i]
        guard p > 0 else { continue }
        guard proc_pidpath(p, &pathBuf, UInt32(pathBuf.count)) > 0 else { continue }
        guard String(cString: pathBuf) == kSingBoxPath else { continue }
        kill(p, SIGTERM)
        var alive = true
        for _ in 0..<10 { if kill(p, 0) != 0 { alive = false; break }; usleep(100_000) }  // kill(p,0)!=0 → 已退出
        if alive { kill(p, SIGKILL) }
        var st: Int32 = 0; waitpid(p, &st, WNOHANG)   // 若恰是本进程子进程，顺手 reap 掉僵尸
    }
}

/// 停内核：先停跟踪到的 pid（SIGTERM 优雅退出，保 TUN 路由正常拆除），再兜底扫掉任何未跟踪的 root 内核孤儿。
/// 阻塞的等待循环不在锁内，故不会卡住看门狗或其它命令。
func stopSingBox() {
    let pid = loadPID()
    if pid > 0 {
        kill(pid, SIGTERM)
        var status: Int32 = 0
        var exited = false
        for _ in 0..<30 {
            let r = waitpid(pid, &status, WNOHANG)
            // ECHILD：看门狗线程的 reapIfExited 抢先回收了 → 同样是已退出。不认它会白等 3s，
            // 还会以 root 向一个已释放（可能被复用）的 pid 发 SIGKILL。
            if r == pid || (r == -1 && errno == ECHILD) { exited = true; break }
            usleep(100_000)
        }
        if !exited { kill(pid, SIGKILL); waitpid(pid, &status, 0) }
        clearPID(ifEqual: pid)
    }
    sweepStrayRootKernels()   // 兜底：pid 跟踪不到的孤儿（helper 重装/重启遗留）也清掉，否则它一直占 7890
}

// MARK: 配置清洗（root 信任边界）
// socket 只认安装者 uid，但该用户下任意进程都能连；Mixin 也允许用户写任意 JSON。若原样以 root 运行，
// 配置里的路径字段就成了「免密 root 写任意文件 / 执行任意程序」的通道。故 helper 在写配置前强制清洗：
//  - 内核工作目录固定为 kSupportDir（-D），相对路径只落在 root-only 目录里；
//  - 已知的 root 写入点改写到 kSupportDir 下的固定文件名；
//  - 会以 root 写目录或执行外部程序的字段 / 出站类型直接拒绝（Sail 自身从不生成它们）。
// 这是黑名单：sing-box 新版本若新增写路径字段，需在此补充并提升 kHelperVersion（已核对至 1.14.7）。

/// 出现即拒绝的键（在配置任意层级）：会以 root 写目录/文件或执行外部程序。
let kDeniedKeys: Set<String> = [
    "data_directory",   // acme 证书目录、tor 数据目录
    "cache_path",       // ssm-api 服务缓存
    "config_path",      // derp 服务配置（会写入）
    "executable_path",  // tor 可执行文件 → root 执行任意程序
    "torrc",
    "state_directory",    // tailscale 状态目录
    "taildrop_directory", // tailscale 接收文件目录（1.14+）
    "pid_file",           // network namespace（1.14+）
    "usages_path",        // ccm / ocm 服务用量统计（1.14+）
    "credential_path",    // ccm / ocm 服务会回写刷新后的凭据（1.14+）
    "wrapper_path",       // openconnect 端点 csd / hip / tncc 主机检查：执行外部程序（1.14+）
    "ssh_server",         // tailscale 端点内置 SSH 服务：等于对外开放 root 登录（1.14+）
]
/// 出现即拒绝的顶层段（非空时）：services 会以 root 起额外服务（API 远控、DNS resolved、USB/IP 等），
/// network_namespaces 会改动系统网络命名空间；Sail 自身都不生成。
let kDeniedSections: Set<String> = ["services", "network_namespaces"]
/// 出现即拒绝的出站 / 端点类型。
let kDeniedTypes: Set<String> = ["tor"]

/// 清洗逻辑按名字查找的全部键。sing-box（Go encoding/json）匹配键名**不区分大小写**，`log.OUTPUT`、`Services`
/// 与小写写法等效；清洗若只认小写就能被绕过。故检查前先把这些键归一成小写。新增检查项时须一并加进来。
let kSensitiveKeys: Set<String> = kDeniedKeys.union(kDeniedSections).union([
    "type", "outbounds", "endpoints", "log", "output",
    "experimental", "cache_file", "path", "clash_api", "external_ui",
])

/// 按 Go 的折叠规则归一键名：先大写再小写，才能覆盖 `ſ`(U+017F)→s、`K`(U+212A)→k 这类特殊等价字符。
func foldKey(_ k: String) -> String { k.uppercased().lowercased() }

/// 递归归一敏感键名。同一对象里出现折叠后重名的敏感键 → 返回 nil（内核取哪个不可预期，直接拒绝）。
/// 只改敏感键：其余键（HTTP 头、域名映射等）和所有值保持原样。
func canonicalizeKeys(_ v: Any) -> Any? {
    if let o = v as? [String: Any] {
        var r: [String: Any] = [:]
        for (k, x) in o {
            let f = foldKey(k)
            let key = kSensitiveKeys.contains(f) ? f : k
            guard r[key] == nil, let y = canonicalizeKeys(x) else { return nil }
            r[key] = y
        }
        return r
    }
    if let a = v as? [Any] {
        var r: [Any] = []
        for x in a { guard let y = canonicalizeKeys(x) else { return nil }; r.append(y) }
        return r
    }
    return v
}

/// 清洗配置。返回 (清洗后的 JSON, 给用户看的改写说明) 或错误。
func sanitizeConfig(_ json: String) -> (String?, [String], String?) {
    guard let d = json.data(using: .utf8),
          let parsed = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else {
        return (nil, [], "invalid config json")
    }
    // 0) 键名大小写归一：后续检查与最终写出的配置都基于归一后的对象
    guard var root = canonicalizeKeys(parsed) as? [String: Any] else {
        return (nil, [], "配置含仅大小写不同的重复字段，已拒绝")
    }
    // 1) 递归找禁用键
    func findDenied(_ v: Any, _ path: String) -> String? {
        if let o = v as? [String: Any] {
            for (k, x) in o {
                if kDeniedKeys.contains(k) { return path + "." + k }
                if let hit = findDenied(x, path + "." + k) { return hit }
            }
        } else if let a = v as? [Any] {
            for (i, x) in a.enumerated() { if let hit = findDenied(x, "\(path)[\(i)]") { return hit } }
        }
        return nil
    }
    if let hit = findDenied(root, "") { return (nil, [], "配置含 root 下不允许的字段 \(hit)，已拒绝") }
    for section in ["outbounds", "endpoints"] {
        for case let o as [String: Any] in (root[section] as? [Any] ?? []) {
            if let t = o["type"] as? String, kDeniedTypes.contains(t) {
                return (nil, [], "配置含 root 下不允许的 \(section) 类型 \(t)，已拒绝")
            }
        }
    }

    for section in kDeniedSections {
        if let arr = root[section] as? [Any], !arr.isEmpty { return (nil, [], "配置含 root 下不允许的 \(section) 段，已拒绝") }
        if let obj = root[section] as? [String: Any], !obj.isEmpty { return (nil, [], "配置含 root 下不允许的 \(section) 段，已拒绝") }
    }

    var notes: [String] = []
    // 2) log.output：内核输出已由 helper 经管道写入 kernel.log，不允许另写文件
    if var log = root["log"] as? [String: Any], log["output"] != nil {
        log.removeValue(forKey: "output"); root["log"] = log
        notes.append("已忽略 log.output（TUN 模式内核日志固定写入 kernel.log）")
    }
    // 3) experimental 下的写入点改写到工作目录内的固定名字
    if var exp = root["experimental"] as? [String: Any] {
        if var cf = exp["cache_file"] as? [String: Any] {
            if let p = cf["path"] as? String, p != "cache.db" {
                notes.append("cache_file.path 已改写为工作目录内 cache.db")
            }
            cf["path"] = "cache.db"; exp["cache_file"] = cf
        }
        if var api = exp["clash_api"] as? [String: Any], let ui = api["external_ui"] as? String {
            if ui != "ui" { notes.append("clash_api.external_ui 已改写为工作目录内 ui") }
            api["external_ui"] = "ui"; exp["clash_api"] = api
        }
        root["experimental"] = exp
    }
    guard let out = try? JSONSerialization.data(withJSONObject: root) else { return (nil, [], "配置序列化失败") }
    return (String(decoding: out, as: UTF8.self), notes, nil)
}

// 注意：start 失败回传的 error 文案与上面 notes 文案由 app 侧 `Sail/Core/HelperMessages.swift` 按原文映射本地化，
// 改这里的文案时须同步那边（否则英文界面会原样显示中文）。
func startSingBox(_ rawConfig: String) -> (Bool, String) {

    let (cleaned, notes, err) = sanitizeConfig(rawConfig)
    guard let configJSON = cleaned else { return (false, err ?? "配置无效") }
    // 可信二进制必须存在且属主为 root —— 杜绝「用户换二进制再骗授权」
    var st = stat()
    guard stat(kSingBoxPath, &st) == 0 else { return (false, "内核未安装到特权目录") }
    guard st.st_uid == 0 else { return (false, "内核二进制非 root 所有，拒绝") }
    // 配置写到 root-only 路径
    try? FileManager.default.createDirectory(atPath: kSupportDir, withIntermediateDirectories: true)
    guard (try? configJSON.write(toFile: kConfigPath, atomically: true, encoding: .utf8)) != nil else {
        return (false, "写配置失败")
    }
    chown(kConfigPath, 0, 0); chmod(kConfigPath, 0o600)

    stopSingBox()

    // 内核 stdout/stderr 接管道，由 helper 独占写日志（避免「内核 + helper 同时写一个文件」的截断 race）。
    var fds: [Int32] = [0, 0]
    guard pipe(&fds) == 0 else { return (false, "建管道失败") }
    let readFD = fds[0], writeFD = fds[1]
    // 管道两端标 CLOEXEC：file_actions 已在本次子进程里 dup 到 1/2 后关掉它们（dup 后的 1/2 不带 CLOEXEC，日志照常），
    // 这里再防「后续/并发 spawn 误继承旧管道 fd」。
    guard setCloseOnExec(readFD, "日志管道读端"),
          setCloseOnExec(writeFD, "日志管道写端") else {
        close(readFD)
        close(writeFD)
        return (false, "设置日志管道 CLOEXEC 失败")
    }

    LogWriter.shared.reset()   // 每次启动开一份全新日志
    for n in notes { LogWriter.shared.append(Array("[helper] \(n)\n".utf8)) }

    var fa: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&fa)
    posix_spawn_file_actions_adddup2(&fa, writeFD, 1)   // stdout → 管道写端
    posix_spawn_file_actions_adddup2(&fa, writeFD, 2)   // stderr → 同一管道
    posix_spawn_file_actions_addclose(&fa, readFD)      // 子进程不读管道
    posix_spawn_file_actions_addclose(&fa, writeFD)     // 原始写端已 dup 到 1/2，关掉
    defer { posix_spawn_file_actions_destroy(&fa) }

    var pid: pid_t = 0
    let argv: [UnsafeMutablePointer<CChar>?] =
        [strdup(kSingBoxPath), strdup("run"), strdup("-c"), strdup(kConfigPath), strdup("-D"), strdup(kSupportDir), nil]
    defer { for p in argv where p != nil { free(p) } }
    let rc = posix_spawn(&pid, kSingBoxPath, &fa, nil, argv, environ)
    // 紧跟 spawn 成功立刻记录 pid（在 close(writeFD) 之前），把「子进程已在跑但 helper 仍以为 pid=0」的窗口压到最小：
    // 该窗口内若看门狗判属主离线触发 stopSingBox，会因 loadPID()==0 直接返回、漏杀这刚起的 root 内核成孤儿。
    if rc == 0 { storePID(pid) }
    close(writeFD)   // 父进程必须关掉写端，否则子进程退出后读端永远等不到 EOF
    guard rc == 0 else { close(readFD); return (false, "spawn 失败(\(rc))") }

    // 排空线程：读管道 → 写日志。子进程关闭写端(退出) → read 返回 0(EOF) → 线程结束。
    Thread.detachNewThread {
        var buf = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = read(readFD, &buf, buf.count)
            if n <= 0 { break }
            LogWriter.shared.append(Array(buf[0..<n]))
        }
        close(readFD)
    }
    return (true, "")
}

// MARK: 请求处理

func handle(_ line: String) -> String {
    guard let data = line.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let cmd = obj["cmd"] as? String else { return "{\"ok\":false,\"error\":\"bad request\"}\n" }
    switch cmd {
    case "ping":
        return "{\"ok\":true}\n"
    case "version":
        return "{\"ok\":true,\"version\":\"\(kHelperVersion)\"}\n"
    case "status":
        reapIfExited(); let running = loadPID() > 0
        return "{\"ok\":true,\"running\":\(running)}\n"
    case "stop":
        stopSingBox()
        return "{\"ok\":true}\n"
    case "start":
        let cfg = obj["config"] as? String ?? ""
        guard !cfg.isEmpty else { return "{\"ok\":false,\"error\":\"empty config\"}\n" }
        // 严格校验：必须是合法 JSON 对象，畸形数据直接拒（也避免把垃圾喂给 sing-box）
        guard let d = cfg.data(using: .utf8),
              (try? JSONSerialization.jsonObject(with: d)) is [String: Any] else {
            return "{\"ok\":false,\"error\":\"invalid config json\"}\n"
        }
        let (ok, err) = startSingBox(cfg)
        if ok { return "{\"ok\":true}\n" }
        // err 可能含用户配置里的键名（引号等），必须经序列化转义，不能直接拼进 JSON
        let body = (try? JSONSerialization.data(withJSONObject: ["ok": false, "error": err]))
            .map { String(decoding: $0, as: UTF8.self) } ?? "{\"ok\":false,\"error\":\"start failed\"}"
        return body + "\n"
    default:
        return "{\"ok\":false,\"error\":\"unknown cmd\"}\n"
    }
}

// MARK: CLI 版本查询
// app 用 `sail-helper --version` 问内置 helper 的版本（与装着的对比判旧），故必须在起 socket 服务前先应答并退出。
// 这让 kHelperVersion 成为版本号的唯一来源：app 不再手写期望值，杜绝两处漂移导致每次启动重装弹密码。
if CommandLine.arguments.contains("--version") {
    print(kHelperVersion)
    exit(0)
}

// MARK: socket 服务

signal(SIGPIPE, SIG_IGN)

unlink(kSocketPath)
let listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
guard listenFD >= 0 else { elog("socket() 失败"); exit(1) }
// 别让 posix_spawn 起的 root 内核继承这个特权监听 socket；失败时直接退出，避免留下继承风险。
guard setCloseOnExec(listenFD, "监听 socket") else { exit(1) }

var addr = sockaddr_un()
addr.sun_family = sa_family_t(AF_UNIX)
withUnsafeMutablePointer(to: &addr.sun_path) { p in
    p.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: addr.sun_path)) { dst in
        _ = kSocketPath.withCString { strncpy(dst, $0, MemoryLayout.size(ofValue: addr.sun_path) - 1) }
    }
}
let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
let bindOK = withUnsafePointer(to: &addr) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listenFD, $0, addrLen) }
}
guard bindOK == 0 else { elog("bind() 失败"); exit(1) }
// 仅安装时记录的那个用户可连
chown(kSocketPath, allowedUID, 0)
chmod(kSocketPath, 0o600)
guard listen(listenFD, 8) == 0 else { elog("listen() 失败"); exit(1) }
elog("就绪，allowedUID=\(allowedUID)")

// 后台线程：看门狗——属主 Sail 退出/被强杀就停内核，避免 root TUN 残留占路由表 → 整机断网。
// （日志轮转已由 LogWriter 在写入时处理，看门狗不再管日志。）accept 阻塞主循环，故独立线程。
Thread.detachNewThread {
    var ownerMissing = 0   // 连续判定属主不在的次数
    while true {
        sleep(2)
        // 看门狗不持有任何跨阻塞操作的锁：reapIfExited/loadPID/stopSingBox 内部各自只瞬时持 pidLock，
        // isOwnerAlive 是纯 sysctl 不持锁。故命令端的阻塞（如 stop 的 SIGTERM 等待）永不卡住看门狗。
        reapIfExited()
        if loadPID() > 0 {
            if isOwnerAlive() {
                ownerMissing = 0
            } else {
                ownerMissing += 1
                // ~6s 宽限：避开 Sail「退出→立刻重开」的瞬断，避免误停
                if ownerMissing >= 3 {
                    elog("属主 Sail 已退出，停止内核（撤 TUN）")
                    stopSingBox()
                    ownerMissing = 0
                }
            }
        } else {
            ownerMissing = 0
        }
    }
}

while true {
    let conn = accept(listenFD, nil, nil)
    if conn < 0 { continue }
    defer { close(conn) }   // 任何分支退出本次迭代都关闭连接 FD，杜绝泄露
    // 处理 start 命令时起的内核不应继承这条客户端连接；失败则丢弃本次请求。
    guard setCloseOnExec(conn, "客户端连接") else { continue }
    // 复核调用方 uid（socket 0600 已限到该用户，这里再核一道）
    var uid: uid_t = 0, gid: gid_t = 0
    guard getpeereid(conn, &uid, &gid) == 0, uid == allowedUID else {
        elog("拒绝非法调用方 uid"); continue
    }
    // 读超时，防卡死的客户端拖住单线程守护进程
    var tv = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(conn, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    // 累积读到换行；上限 4MB（大配置也够，且挡住无限灌数据的 DoS）
    let maxReq = 4 << 20
    var reqData = [UInt8](); reqData.reserveCapacity(8192)
    var chunk = [UInt8](repeating: 0, count: 8192)
    var newlineAt: Int? = nil
    while reqData.count < maxReq {
        let n = read(conn, &chunk, chunk.count)
        if n <= 0 { break }   // 0=对端关闭，<0=超时/错误
        if let j = chunk[0..<n].firstIndex(of: 0x0A) { newlineAt = reqData.count + j }  // 只扫新块 → O(n)
        reqData.append(contentsOf: chunk[0..<n])
        if newlineAt != nil { break }
    }
    guard let nl = newlineAt else { continue }   // 无完整请求（超时/超限/截断）→ 丢弃
    let line = String(decoding: reqData[0..<nl], as: UTF8.self)
    let resp = handle(line.trimmingCharacters(in: .whitespacesAndNewlines))
    _ = resp.withCString { write(conn, $0, strlen($0)) }
}
