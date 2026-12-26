import AppKit
import Darwin
import Foundation

// 行为对齐 ~/.zsh/conf.d/05-vpn.zsh 和 06-ssh-tunnel.zsh。
// 改连接状态的函数都在 FileLock 里跑，和后台守护互斥。
// 密码只放进 openconnect 的标准输入，不进参数，也不进日志。

enum LinkPhase: String {
    case checking
    case up
    case degraded
    case down
}

enum WatchdogOwner: String {
    case off
    case shell
    case app
    case both
    case stale
}

struct PortStatus: Identifiable, Equatable {
    var id: Int { localPort }
    var name: String
    var localPort: Int
    var target: String
    var browseLabel: String
    var browseURL: String
    var enabled: Bool
    var listening: Bool
    var httpOK: Bool
}

struct VPNSnapshot: Equatable {
    var phase: LinkPhase = .checking
    var host = ""
    var user = ""
    /// 当前 openconnect 命令行里的主机。用来区分图上的哪一个 VPN 正在连。
    var connectedHost = ""
    var credentialOK = false
    var pid: Int32?
    var processAlive = false
    var routePresent = false
    var gatewayReachable = false
    var watch = WatchdogOwner.off
    var watchFlag = false
    var openconnectInstalled = true
    var sudoOK = true
    /// 还不能免密 sudo 执行的命令。
    var sudoMissing: [String] = []
    /// 当前已连接的系统 VPN 服务名，例如 Shadowrocket。
    var systemUp: Set<String> = []
    /// 正在运行的 openconnect VPN（按 VPNProfile.id → PID）。
    var activeOpenConnect: [UUID: Int32] = [:]
}

struct TunnelSnapshot: Equatable {
    var phase: LinkPhase = .checking
    var jump = ""
    var identityExists = false
    var autosshRunning = false
    var runningJumpHosts: [String] = []
    var ports: [PortStatus] = []
    var watch = WatchdogOwner.off
    var watchFlag = false
    var autosshInstalled = true

    var okCount: Int { ports.filter(\.httpOK).count }
}

enum Engine {
    static let operationQueue = DispatchQueue(label: "netlink.operation")
    /// Shadowrocket / FortiClient 单独排队，不被公司 VPN、隧道的操作锁拖住。
    static let systemVPNQueue = DispatchQueue(label: "netlink.system-vpn")

    /// 只认终端里 `source ~/.zshrc; _vpn_watchdog` 这种进程。
    /// 别的命令行如果刚好带上这个字符串（比如搜索），不算守护进程。
    static func isShellWatchdog(_ command: String, marker: String) -> Bool {
        command.contains("source ~/.zshrc") && command.contains(marker)
    }

    static func classifyWatch(flag: Bool, shell: Bool, serviceAlive: Bool) -> WatchdogOwner {
        if shell && serviceAlive && flag { return .both }
        if shell { return .shell }
        if flag && serviceAlive { return .app }
        if flag { return .stale }
        return .off
    }

    /// 守护进程只有在「标记还在、终端守护不在、当前也不健康、失败次数够了」时才重连。
    static func shouldRestart(flag: Bool, shell: Bool, healthy: Bool, fails: Int, threshold: Int) -> Bool {
        flag && !shell && !healthy && fails >= threshold
    }

    /// 守护连续重连时的等待时间：第 1 次重连之后等 base，之后每次翻倍，最多 cap。
    /// 目标本身起不来（比如远端拒绝连接）时，重连一万次也没用，只会白白消耗进程和日志。
    static func restartDelay(afterAttempts attempts: Int, base: TimeInterval = 30, cap: TimeInterval = 1800) -> TimeInterval {
        guard attempts > 0 else { return 0 }
        let exponent = min(attempts - 1, 20)
        return min(cap, base * pow(2, Double(exponent)))
    }

    static func vpnPidFile(for profile: VPNProfile, config: AppConfig) -> String {
        if profile.id == VPNProfile.primary {
            return PathExpander.expand(config.vpnPidFile)
        }
        return vpnRuntimeDir().appendingPathComponent("\(profile.id.uuidString).pid").path
    }

    static func vpnLogFile(for profile: VPNProfile, config: AppConfig) -> String {
        if profile.id == VPNProfile.primary {
            return PathExpander.expand(config.vpnLogFile)
        }
        return vpnRuntimeDir().appendingPathComponent("\(profile.id.uuidString).log").path
    }

    static func vpnWatchdogFile(for profile: VPNProfile, config: AppConfig) -> String {
        if profile.id == VPNProfile.primary {
            return PathExpander.expand(config.vpnWatchdogFile)
        }
        return vpnRuntimeDir().appendingPathComponent("\(profile.id.uuidString).watchdog").path
    }

    private static func vpnRuntimeDir() -> URL {
        let dir = ConfigStore.directory.appendingPathComponent("vpns", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func posixQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func defaultVPNCScript(openconnectPath: String) -> String? {
        var candidates: [String] = []
        let binDir = (openconnectPath as NSString).deletingLastPathComponent
        let prefix = (binDir as NSString).deletingLastPathComponent
        if !prefix.isEmpty && prefix != "/" {
            candidates.append((prefix as NSString).appendingPathComponent("etc/vpnc/vpnc-script"))
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/etc/vpnc/vpnc-script",
            "/usr/local/etc/vpnc/vpnc-script",
            "/etc/vpnc/vpnc-script",
        ])
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func vpncWrapperScript(config: AppConfig, logPath: String) -> String? {
        guard let wrapper = Bundle.main.url(forResource: "vpnc-script-netlink", withExtension: "sh")?.path,
              FileManager.default.isExecutableFile(atPath: wrapper),
              let real = defaultVPNCScript(openconnectPath: config.openconnectPath) else {
            return nil
        }
        return "\(posixQuote(wrapper)) \(posixQuote(real)) \(posixQuote(logPath))"
    }

    static func openConnectArguments(
        host: String,
        user: String,
        pidFile: String,
        timeout: Int,
        vpnProtocol: String = "anyconnect",
        serverCert: String = "",
        script: String? = nil,
        resolve: String? = nil
    ) -> [String] {
        var args = [
            "--protocol=\(vpnProtocol)",
            "--non-inter",
            host,
            "--background",
            "--pid-file=\(pidFile)",
            "--user=\(user)",
            "--passwd-on-stdin",
            "--reconnect-timeout=\(timeout)",
        ]
        if let resolve { args.append("--resolve=\(resolve)") }
        let trimmedCert = serverCert.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedCert.isEmpty {
            args.append("--servercert=\(trimmedCert)")
        }
        if let script, !script.isEmpty {
            args.append("--script=\(script)")
        }
        return args
    }

    static func autosshArguments(config: AppConfig, forwards: [Forward]? = nil) -> [String] {
        let chosen = forwards ?? config.forwards.filter { ($0.jumpID ?? Jump.primary) == Jump.primary }
        let jump = chosen.first.map { config.jump(for: $0) }
        var arguments = [
            "-M", "0", "-f", "-N",
            "-E", PathExpander.expand(config.tunnelLogFile),
            "-i", PathExpander.expand(jump?.identityFile ?? config.identityFile),
            "-o", "ServerAliveInterval=30",
            "-o", "ServerAliveCountMax=3",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "StrictHostKeyChecking=accept-new",
        ]
        for forward in chosen {
            arguments.append("-L")
            arguments.append(forward.spec)
        }
        arguments.append(jump?.host ?? config.jumpHost)
        return arguments
    }

    static func probe(heal: Bool = true) -> (VPNSnapshot, TunnelSnapshot) {
        let config = ConfigStore.load()
        let procs = Shell.processes()
        var vpn = vpnSnapshot(config: config, procs: procs, ping: true)
        let tunnel = tunnelSnapshot(config: config, procs: procs)
        vpn.sudoMissing = Setup.sudoMissing(config: config)
        vpn.sudoOK = vpn.sudoMissing.isEmpty
        if heal {
            healIfNeeded(vpn: vpn, tunnel: tunnel)
        }
        return (vpn, tunnel)
    }

    /// 配置文件坏了的时候 load() 给的是默认值，拿它去连接只会连错地方。
    private static func configUsable() -> Bool {
        if ConfigStore.isCorrupt {
            emit(tr("配置文件读不了，先在应用里修好或重新保存，再连接", "Can't read the config file. Fix it or save it again in the app, then connect"))
            return false
        }
        return true
    }

    static func connectVPN(enableWatch: Bool, takeOverWatch: Bool, credentialFile: String? = nil) {
        if let file = credentialFile {
            let config = ConfigStore.load()
            if let profile = config.vpns.first(where: { $0.isOpenConnect && $0.credentialFile == file }) {
                connectVPNProfile(profile.id, enableWatch: enableWatch, takeOverWatch: takeOverWatch)
                return
            }
        }
        connectVPNProfile(VPNProfile.primary, enableWatch: enableWatch, takeOverWatch: takeOverWatch)
    }

    static func disconnectVPN() {
        disconnectVPNProfile(VPNProfile.primary)
    }

    static func connectVPNProfile(_ id: UUID, enableWatch: Bool, takeOverWatch: Bool) {
        FileLock.with {
            guard configUsable() else { return }
            let config = ConfigStore.load()
            guard let profile = config.vpns.first(where: { $0.id == id && $0.isOpenConnect }) else {
                emit(tr("找不到这个 VPN 配置", "Couldn't find this VPN profile"))
                return
            }
            var procs = Shell.processes()
            if let pid = openConnectPID(for: profile, config: config, procs: procs) {
                emit(tr("\(profile.name) 已在运行（PID \(pid)）", "\(profile.name) is already running (PID \(pid))"))
                arrangeWatch(for: profile, config: config, procs: procs, enable: enableWatch, takeOver: takeOverWatch)
                return
            }
            if profile.isFortinet, systemVPNStatus("VPN") == "Connected" {
                emit(tr("正在断开旧的 FortiClient 系统连接", "Disconnecting the legacy FortiClient system VPN"))
                if !FortiClient.disconnectLegacyIfRunning() {
                    emit(tr("请先在 FortiClient 中断开旧连接后再试", "Disconnect the legacy FortiClient tunnel first and try again"))
                    return
                }
            }
            if profile.id == VPNProfile.primary {
                stopShellWatchdog("_vpn_watchdog")
            }
            switch startOpenConnect(config, profile: profile) {
            case .connected(let pid, let seconds):
                emit(tr("\(profile.name) 已连接（PID \(pid)，\(seconds) 秒）", "\(profile.name) connected (PID \(pid), \(seconds)s)"))
                procs = Shell.processes()
                arrangeWatch(for: profile, config: config, procs: procs, enable: enableWatch, takeOver: true)
            case .degraded:
                emit(tr("\(profile.name) 进程在运行，但路由还没出现", "\(profile.name) process is running, but the route hasn't appeared yet"))
                emit(logTail(vpnLogFile(for: profile, config: config)))
            case .failed:
                let tail = logTail(vpnLogFile(for: profile, config: config))
                if let hint = FortiClient.extractServerCertHint(from: tail) {
                    emit(tr("\(profile.name) 证书未受信任，请在编辑中填入或获取证书指纹（\(hint)）", "\(profile.name) certificate isn't trusted. Fetch or enter the server cert pin in Edit (\(hint))"))
                } else {
                    emit(tr("\(profile.name) 启动失败", "\(profile.name) failed to start"))
                }
                emit(tail)
            }
        }
    }

    static func disconnectVPNProfile(_ id: UUID) {
        FileLock.with {
            let config = ConfigStore.load()
            guard let profile = config.vpns.first(where: { $0.id == id && $0.isOpenConnect }) else { return }
            writeFlag(vpnWatchdogFile(for: profile, config: config), false)
            if profile.id == VPNProfile.primary {
                stopShellWatchdog("_vpn_watchdog")
            }
            stopOpenConnect(profile: profile, config: config)
            syncWanted(config: config)
            sleep(0.5)
            if openConnectPID(for: profile, config: config, procs: Shell.processes()) == nil {
                emit(tr("\(profile.name) 已断开", "\(profile.name) disconnected"))
            } else {
                emit(tr("\(profile.name) 的 openconnect 进程还没退出", "The openconnect process for \(profile.name) hasn't exited"))
            }
        }
    }

    static func restartVPNProfile(_ id: UUID, enableWatch: Bool) {
        disconnectVPNProfile(id)
        sleep(2)
        connectVPNProfile(id, enableWatch: enableWatch, takeOverWatch: true)
    }

    static func setVPNProfileWatch(_ id: UUID, on: Bool) {
        FileLock.with {
            let config = ConfigStore.load()
            guard let profile = config.vpns.first(where: { $0.id == id && $0.isOpenConnect }) else { return }
            if profile.id == VPNProfile.primary {
                setVPNWatch(on: on)
                return
            }
            writeFlag(vpnWatchdogFile(for: profile, config: config), on)
            if on {
                startServiceIfNeeded()
                emit(tr("已开启 \(profile.name) 自动重连", "\(profile.name) auto-reconnect on"))
            } else {
                syncWanted(config: config)
                emit(tr("已关闭 \(profile.name) 自动重连，当前连接保持不变", "\(profile.name) auto-reconnect off. The current connection stays as is"))
            }
        }
    }

    /// Shadowrocket 是 iOS 应用在 Mac 上跑的，`scutil --nc` 里看不到它。
    /// 装没装看应用目录，开没开看它的 PacketTunnel 扩展进程。
    static let shadowrocketApp = "/Applications/Shadowrocket.app"

    static func shadowrocketInstalled() -> Bool {
        FileManager.default.fileExists(atPath: shadowrocketApp)
    }

    static func shadowrocketRunning(in procs: [Proc]? = nil) -> Bool {
        (procs ?? Shell.processes()).contains {
            $0.command.contains("/Shadowrocket.app/PlugIns/PacketTunnel.appex/")
        }
    }

    /// Shadowrocket 没有可调用的开关，只能打开应用让人点。状态会在下一次检查里自己更新。
    private static func handOffShadowrocket(_ title: String, wantOn: Bool) {
        emit(tr("\(title) 没有命令行开关，已打开应用，请在里面\(wantOn ? "打开" : "关闭")开关", "\(title) has no command-line switch. Opened the app; turn it \(wantOn ? "on" : "off") there"))
        _ = Shell.run("/usr/bin/open", [shadowrocketApp], timeout: 8)
    }

    static func systemVPNInstalled(_ name: String, bundleHint: String = "") -> Bool {
        if name == "Shadowrocket" { return shadowrocketInstalled() }
        let listed = Shell.run("/usr/sbin/scutil", ["--nc", "list"], timeout: 5).stdout
        return listed.split(whereSeparator: \.isNewline).contains { line in
            line.contains("\"\(name)\"") && (bundleHint.isEmpty || line.contains(bundleHint))
        }
    }

    static func systemVPNStatus(_ name: String) -> String {
        if name == "Shadowrocket" { return shadowrocketRunning() ? "Connected" : "Disconnected" }
        let text = Shell.run("/usr/sbin/scutil", ["--nc", "status", name], timeout: 5).stdout
        return text.split(whereSeparator: \.isNewline).first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
    }

    /// 系统 VPN 不走公司 VPN/隧道那把操作锁，避免后台守护卡住时连断开都点不动。
    static func connectSystemVPN(_ name: String, label: String = "", kind: String = "") {
        let title = label.isEmpty ? name : label
        if systemVPNStatus(name) == "Connected" {
            emit(tr("\(title) 已在运行", "\(title) is already running"))
            return
        }
        if kind == "shadowrocket" {
            handOffShadowrocket(title, wantOn: true)
            return
        }
        emit(tr("正在连接 \(title)", "Connecting \(title)"))
        _ = Shell.run("/usr/sbin/scutil", ["--nc", "start", name], timeout: 8)
        if waitSystemVPN(name, until: "Connected", seconds: 20) {
            emit(tr("\(title) 已连接", "\(title) connected"))
        } else {
            emit(tr("\(title) 还没连上", "\(title) isn't connected yet"))
        }
    }

    static func disconnectSystemVPN(_ name: String, label: String = "", kind: String = "") {
        let title = label.isEmpty ? name : label
        if kind == "shadowrocket" {
            handOffShadowrocket(title, wantOn: false)
            return
        }
        emit(tr("正在断开 \(title)", "Disconnecting \(title)"))
        _ = Shell.run("/usr/sbin/scutil", ["--nc", "stop", name], timeout: 8)
        if waitSystemVPN(name, until: "Disconnected", seconds: 8) {
            emit(tr("\(title) 已断开", "\(title) disconnected"))
        } else {
            emit(tr("\(title) 还在连接", "\(title) is still connected"))
        }
    }

    static func restartSystemVPN(_ name: String, label: String = "", kind: String = "") {
        disconnectSystemVPN(name, label: label, kind: kind)
        Thread.sleep(forTimeInterval: 1)
        connectSystemVPN(name, label: label, kind: kind)
    }

    /// Shadowrocket / FortiClient 的图形界面。守护进程不在这里。
    static func systemVPNAppPath(kind: String) -> String? {
        switch kind {
        case "shadowrocket": return "/Applications/Shadowrocket.app"
        case "forticlient": return "/Applications/FortiClient.app"
        default: return nil
        }
    }

    static func systemVPNBundleID(kind: String) -> String? {
        systemVPNBundleIDs(kind: kind).first
    }

    /// 主程序和它带起来的界面进程。系统守护和网络扩展不在这里。
    static func systemVPNBundleIDs(kind: String) -> [String] {
        switch kind {
        case "shadowrocket":
            return ["com.liguangming.Shadowrocket"]
        case "forticlient":
            return [
                "com.fortinet.FortiClient",
                "com.fortinet.forticlient.FortiClientAgent",
                "com.fortinet.FctMiscAgent",
                "com.fortinet.forticlient.macos.vpn",
            ]
        default:
            return []
        }
    }

    /// 用进程命令行判断是不是这个应用自己的进程。系统目录里的守护进程不算。
    static func isSystemVPNAppProcess(kind: String, command: String) -> Bool {
        switch kind {
        case "shadowrocket":
            return command.contains("/Shadowrocket.app/")
        case "forticlient":
            if command.contains("/Library/Application Support/Fortinet/") { return false }
            if command.contains("/Library/SystemExtensions/") { return false }
            return command.contains("/FortiClient.app/")
                || command.contains("/FortiTray.app/")
                || command.contains("/FortiClientAgent.app/")
                || command.contains("/FctMiscAgent.app/")
        default:
            return false
        }
    }

    static func openSystemVPNApp(kind: String, label: String) {
        guard let path = systemVPNAppPath(kind: kind) else {
            emit(tr("\(label) 不是可打开的系统 VPN", "\(label) isn't a system VPN that can be opened"))
            return
        }
        guard FileManager.default.fileExists(atPath: path) else {
            emit(tr("找不到 \(label)", "\(label) not found"))
            return
        }
        emit(tr("正在打开 \(label)", "Opening \(label)"))
        let result = Shell.run("/usr/bin/open", [path], timeout: 8)
        if result.ok {
            emit(tr("已打开 \(label)", "Opened \(label)"))
        } else {
            emit(tr("\(label) 打开失败", "Couldn't open \(label)"))
        }
    }

    /// 先断开这个系统 VPN，再结束它的界面进程。系统目录里的守护进程保留。
    static func quitSystemVPNApp(service: String, kind: String, label: String) {
        if systemVPNStatus(service) == "Connected", kind != "shadowrocket" {
            disconnectSystemVPN(service, label: label, kind: kind)
        }
        endSystemVPNApp(kind: kind, label: label)
    }

    private static func endSystemVPNApp(kind: String, label: String) {
        let ids = systemVPNBundleIDs(kind: kind)
        guard !ids.isEmpty else {
            emit(tr("\(label) 不是可退出的系统 VPN", "\(label) isn't a system VPN that can be quit"))
            return
        }
        let before = systemVPNAppProcesses(kind: kind)
        let apps = ids.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
        if before.isEmpty && apps.isEmpty {
            emit(tr("\(label) 没在运行", "\(label) isn't running"))
            return
        }
        emit(tr("正在退出 \(label)", "Quitting \(label)"))
        for app in apps {
            _ = app.terminate()
        }
        if waitUntilAppGone(kind: kind, seconds: 2) {
            emit(tr("\(label) 已退出", "\(label) quit"))
            return
        }
        for app in ids.flatMap({ NSRunningApplication.runningApplications(withBundleIdentifier: $0) }) {
            app.forceTerminate()
        }
        signalSystemVPNApp(kind: kind, signal: SIGTERM)
        if waitUntilAppGone(kind: kind, seconds: 2) {
            emit(tr("\(label) 已退出", "\(label) quit"))
            return
        }
        signalSystemVPNApp(kind: kind, signal: SIGKILL)
        if waitUntilAppGone(kind: kind, seconds: 2) {
            emit(tr("\(label) 已退出", "\(label) quit"))
        } else {
            emit(tr("\(label) 还没退出", "\(label) hasn't quit yet"))
        }
    }

    private static func systemVPNAppProcesses(kind: String) -> [Proc] {
        let selfPid = ProcessInfo.processInfo.processIdentifier
        return Shell.processes().filter { proc in
            proc.pid != selfPid && isSystemVPNAppProcess(kind: kind, command: proc.command)
        }
    }

    private static func signalSystemVPNApp(kind: String, signal: Int32) {
        for proc in systemVPNAppProcesses(kind: kind) {
            _ = Darwin.kill(proc.pid, signal)
        }
    }

    private static func waitUntilAppGone(kind: String, seconds: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if systemVPNAppProcesses(kind: kind).isEmpty { return true }
            Thread.sleep(forTimeInterval: 0.3)
        }
        return systemVPNAppProcesses(kind: kind).isEmpty
    }

    private static func waitSystemVPN(_ name: String, until wanted: String, seconds: TimeInterval) -> Bool {
        if systemVPNStatus(name) == wanted || (wanted == "Disconnected" && systemVPNStatus(name).isEmpty) {
            return true
        }
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            let status = systemVPNStatus(name)
            if status == wanted || (wanted == "Disconnected" && status.isEmpty) {
                return true
            }
            Thread.sleep(forTimeInterval: 0.4)
        }
        return systemVPNStatus(name) == wanted
    }

    static func restartVPN(enableWatch: Bool, credentialFile: String? = nil) {
        disconnectVPN()
        sleep(2)
        connectVPN(enableWatch: enableWatch, takeOverWatch: true, credentialFile: credentialFile)
    }

    static func connectTunnel(enableWatch: Bool, takeOverWatch: Bool, startVPNIfNeeded: Bool) {
        FileLock.with {
            guard configUsable() else { return }
            ConfigStore.mutate { config in
                for index in config.forwards.indices {
                    config.forwards[index].enabled = true
                }
            }
            let config = ConfigStore.load()
            let pending = config.forwards.filter { !forwardUp($0) }
            if pending.isEmpty {
                emit(tr("隧道已在运行", "Tunnel is already running"))
                arrangeTunnelWatch(config: config, procs: Shell.processes(), enable: enableWatch, takeOver: takeOverWatch)
                return
            }
            stopShellWatchdog("_tunnel_watchdog")
            var started = false
            for forward in pending {
                guard ensureJump(config, jump: config.jump(for: forward), startVPNIfNeeded: startVPNIfNeeded) else { return }
                if let pid = listeners(forward.localPort).first {
                    emit(tr("\(forward.name) 的端口 \(forward.localPort) 已被占用（PID \(pid)）", "Port \(forward.localPort) for \(forward.name) is already in use (PID \(pid))"))
                    continue
                }
                emit(tr("启动 \(forward.name)", "Starting \(forward.name)"))
                if startAutossh(config, forwards: [forward]) {
                    started = true
                }
            }
            guard started else {
                emit(tr("autossh 启动失败", "autossh failed to start"))
                emit(logTail(config.tunnelLogFile))
                return
            }
            if waitForPorts(config, seconds: 12) {
                emit(tr("隧道已就绪", "Tunnel is ready"))
                arrangeTunnelWatch(config: config, procs: Shell.processes(), enable: enableWatch, takeOver: true)
            } else {
                emit(tr("隧道还没完全就绪", "Tunnel isn't fully ready yet"))
                emit(logTail(config.tunnelLogFile))
            }
        }
    }

    static func connectForward(localPort: Int, enableWatch: Bool, startVPNIfNeeded: Bool) {
        FileLock.with {
            guard configUsable() else { return }
            ConfigStore.mutate { config in
                if let index = config.forwards.firstIndex(where: { $0.localPort == localPort }) {
                    config.forwards[index].enabled = true
                }
            }
            let config = ConfigStore.load()
            guard let forward = config.forwards.first(where: { $0.localPort == localPort }) else {
                emit(tr("没有本地端口 \(localPort) 的转发", "No forward on local port \(localPort)"))
                return
            }
            if forwardUp(forward) {
                emit(tr("\(forward.name) 已在运行", "\(forward.name) is already running"))
                arrangeTunnelWatch(config: config, procs: Shell.processes(), enable: enableWatch, takeOver: false)
                return
            }
            guard ensureJump(config, jump: config.jump(for: forward), startVPNIfNeeded: startVPNIfNeeded) else { return }
            if let pid = listeners(forward.localPort).first {
                emit(tr("\(forward.name) 的端口 \(forward.localPort) 已被占用（PID \(pid)）", "Port \(forward.localPort) for \(forward.name) is already in use (PID \(pid))"))
                return
            }
            emit(tr("启动 \(forward.name)", "Starting \(forward.name)"))
            guard startAutossh(config, forwards: [forward]) else {
                emit(tr("\(forward.name) 启动失败", "\(forward.name) failed to start"))
                emit(logTail(config.tunnelLogFile))
                return
            }
            if waitForForward(forward, seconds: 12) {
                emit(tr("\(forward.name) 已就绪", "\(forward.name) is ready"))
                arrangeTunnelWatch(config: config, procs: Shell.processes(), enable: enableWatch, takeOver: false)
            } else {
                emit(tr("\(forward.name) 还没就绪", "\(forward.name) isn't ready yet"))
                emit(logTail(config.tunnelLogFile))
            }
        }
    }

    static func disconnectForward(localPort: Int) {
        FileLock.with {
            guard configUsable() else { return }
            ConfigStore.mutate { config in
                if let index = config.forwards.firstIndex(where: { $0.localPort == localPort }) {
                    config.forwards[index].enabled = false
                }
            }
            let config = ConfigStore.load()
            guard let forward = config.forwards.first(where: { $0.localPort == localPort }) else {
                emit(tr("没有本地端口 \(localPort) 的转发", "No forward on local port \(localPort)"))
                return
            }
            if shellWatchdogAlive("_tunnel_watchdog") {
                stopShellWatchdog("_tunnel_watchdog")
                emit(tr("已停掉终端里的隧道守护，避免它把这条转发重新拉起来", "Stopped the terminal tunnel watchdog so it won't bring this forward back up"))
            }
            let shared = Shell.processes().contains { proc in
                proc.command.contains(forward.spec)
                    && config.forwards.contains { $0.localPort != forward.localPort && proc.command.contains($0.spec) }
            }
            if shared {
                emit(tr("\(forward.name) 和其他转发在同一个进程里，其余的会重新连上", "\(forward.name) shares a process with other forwards; the others will reconnect"))
            }
            stopForward(config, forward, restoreOthers: true)
            sleep(1)
            if listeners(forward.localPort).isEmpty {
                emit(tr("\(forward.name) 已断开", "\(forward.name) disconnected"))
            } else {
                emit(tr("\(forward.name) 的端口还没释放", "The port for \(forward.name) hasn't been released yet"))
            }
        }
    }

    static func disconnectTunnel() {
        FileLock.with {
            ConfigStore.mutate { config in
                for index in config.forwards.indices {
                    config.forwards[index].enabled = false
                }
            }
            let config = ConfigStore.load()
            writeFlag(config.tunnelWatchdogFile, false)
            stopShellWatchdog("_tunnel_watchdog")
            stopTunnelProcesses(config)
            syncWanted(config: config)
            sleep(1)
            if occupiedPort(config) == nil {
                emit(tr("隧道已断开", "Tunnel disconnected"))
            } else {
                emit(tr("还有转发端口没释放", "Some forward ports haven't been released"))
            }
        }
    }

    static func restartTunnel(enableWatch: Bool) {
        disconnectTunnel()
        sleep(2)
        connectTunnel(enableWatch: enableWatch, takeOverWatch: true, startVPNIfNeeded: true)
    }

    static func disconnectAll() {
        disconnectTunnel()
        let config = ConfigStore.load()
        for profile in config.vpns where profile.isOpenConnect {
            disconnectVPNProfile(profile.id)
        }
        stopAppService()
    }

    static func takeOverVPN() {
        FileLock.with {
            let config = ConfigStore.load()
            stopShellWatchdog("_vpn_watchdog")
            writeFlag(config.vpnWatchdogFile, true)
            startServiceIfNeeded()
            emit(tr("VPN 自动重连已改由本应用负责", "VPN auto-reconnect is now handled by this app"))
        }
    }

    static func takeOverTunnel() {
        FileLock.with {
            let config = ConfigStore.load()
            stopShellWatchdog("_tunnel_watchdog")
            writeFlag(config.tunnelWatchdogFile, true)
            startServiceIfNeeded()
            emit(tr("隧道自动重连已改由本应用负责", "Tunnel auto-reconnect is now handled by this app"))
        }
    }

    static func setVPNWatch(on: Bool) {
        FileLock.with {
            let config = ConfigStore.load()
            if on {
                stopShellWatchdog("_vpn_watchdog")
                writeFlag(config.vpnWatchdogFile, true)
                startServiceIfNeeded()
                emit(tr("已开启 VPN 自动重连", "VPN auto-reconnect on"))
            } else {
                writeFlag(config.vpnWatchdogFile, false)
                stopShellWatchdog("_vpn_watchdog")
                syncWanted(config: config)
                emit(tr("已关闭 VPN 自动重连，当前连接保持不变", "VPN auto-reconnect off. The current connection stays as is"))
            }
        }
    }

    static func setTunnelWatch(on: Bool) {
        FileLock.with {
            let config = ConfigStore.load()
            if on {
                stopShellWatchdog("_tunnel_watchdog")
                writeFlag(config.tunnelWatchdogFile, true)
                startServiceIfNeeded()
                emit(tr("已开启隧道自动重连", "Tunnel auto-reconnect on"))
            } else {
                writeFlag(config.tunnelWatchdogFile, false)
                stopShellWatchdog("_tunnel_watchdog")
                syncWanted(config: config)
                emit(tr("已关闭隧道自动重连，当前连接保持不变", "Tunnel auto-reconnect off. The current connection stays as is"))
            }
        }
    }

    static func vpnHealthy(config: AppConfig, procs: [Proc]) -> Bool {
        guard processAlive(config: config, procs: procs) else { return false }
        guard routePresent(config.routeMarker) else { return false }
        return ping(config.pingHost)
    }

    static func tunnelHealthy(config: AppConfig) -> Bool {
        let wanted = config.forwards.filter(\.enabled)
        guard !wanted.isEmpty else { return true }
        for forward in wanted where !forwardUp(forward) {
            return false
        }
        return true
    }

    /// 失败时不会清掉守护标记。锁只包住真正改进程的步骤，睡眠时放开。
    static func restartVPNPreservingFlag(config: AppConfig) {
        guard flag(config.vpnWatchdogFile) else { return }
        guard !shellWatchdogAlive("_vpn_watchdog") else { return }
        let primary = primaryProfile(in: config)
        emitLog(config.vpnLogFile, tr("强制重启 VPN", "Force-restarting VPN"))
        FileLock.with { stopOpenConnect(profile: primary, config: config) }
        sleep(3)
        guard flag(config.vpnWatchdogFile) else { return }
        _ = startOpenConnect(config, profile: primary)
    }

    static func restartVPNProfilePreservingFlag(profile: VPNProfile, config: AppConfig) {
        let watchdog = vpnWatchdogFile(for: profile, config: config)
        let log = vpnLogFile(for: profile, config: config)
        guard flag(watchdog) else { return }
        emitLog(log, tr("强制重启 \(profile.name)", "Force-restarting \(profile.name)"))
        FileLock.with { stopOpenConnect(profile: profile, config: config) }
        sleep(3)
        guard flag(watchdog) else { return }
        _ = startOpenConnect(config, profile: profile)
    }

    static func restartTunnelPreservingFlag(config: AppConfig) {
        guard flag(config.tunnelWatchdogFile) else { return }
        guard !shellWatchdogAlive("_tunnel_watchdog") else { return }
        let down = config.forwards.filter { $0.enabled && !forwardUp($0) }
        guard !down.isEmpty else { return }
        emitLog(config.tunnelLogFile, tr("隧道异常，重连 \(down.map(\.name).joined(separator: "、"))", "Tunnel unhealthy, reconnecting \(down.map(\.name).joined(separator: ", "))"))
        FileLock.with {
            for forward in down {
                stopForward(config, forward, restoreOthers: false)
            }
        }
        sleep(2)
        guard flag(config.tunnelWatchdogFile) else { return }
        FileLock.with {
            for forward in down {
                _ = startAutossh(config, forwards: [forward])
            }
            restoreEnabled(config, except: Set(down.map(\.localPort)))
        }
    }

    static func flag(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: PathExpander.expand(path))
    }

    static func serviceAlive() -> Bool {
        let path = ConfigStore.servicePIDPath
        guard let text = try? String(contentsOfFile: path, encoding: .utf8),
              let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              pid > 0, pid != getpid() else { return false }
        return Shell.processes().contains { $0.pid == pid && $0.command.contains("--service") }
    }

    /// 清掉守护标记并停掉本应用拉起的 `--service`。不嵌套 FileLock。
    static func stopAppService() {
        ConfigStore.setWanted(false)
        let path = ConfigStore.servicePIDPath
        guard let text = try? String(contentsOfFile: path, encoding: .utf8),
              let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              pid > 0,
              pid != getpid() else { return }
        let procs = Shell.processes()
        guard procs.contains(where: { $0.pid == pid && $0.command.contains("NetLink") && $0.command.contains("--service") }) else {
            return
        }
        signal(pid, sudo: false)
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if !Shell.processes().contains(where: { $0.pid == pid }) { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        if Shell.processes().contains(where: { $0.pid == pid }) {
            signal(pid, sudo: false, force: true)
            Thread.sleep(forTimeInterval: 0.2)
        }
        try? FileManager.default.removeItem(atPath: path)
        emit(tr("后台守护已停", "Background service stopped"))
    }

    static func ensureService() {
        FileLock.with {
            startServiceIfNeeded()
        }
    }

    // MARK: - Snapshots

    private static func vpnSnapshot(config: AppConfig, procs: [Proc], ping: Bool) -> VPNSnapshot {
        var snap = VPNSnapshot()
        snap.openconnectInstalled = FileManager.default.isExecutableFile(atPath: config.openconnectPath)
        snap.watchFlag = flag(config.vpnWatchdogFile)
        let shell = procs.contains { isShellWatchdog($0.command, marker: "_vpn_watchdog") }
        snap.watch = classifyWatch(flag: snap.watchFlag, shell: shell, serviceAlive: serviceAlive())
        if let credential = Credentials.load(file: config.credentialFile) {
            snap.credentialOK = true
            snap.host = credential.host
            snap.user = credential.user
        }
        snap.activeOpenConnect = [:]
        for profile in config.vpns where profile.isOpenConnect {
            if let pid = openConnectPID(for: profile, config: config, procs: procs) {
                snap.activeOpenConnect[profile.id] = pid
            }
        }
        let primary = primaryProfile(in: config)
        snap.pid = snap.activeOpenConnect[primary.id] ?? readPID(vpnPidFile(for: primary, config: config))
        snap.processAlive = snap.activeOpenConnect[primary.id] != nil
        if let pid = snap.activeOpenConnect[primary.id],
           let proc = procs.first(where: { $0.pid == pid }),
           let host = hostInOpenConnect(proc.command) {
            snap.connectedHost = host
        } else {
            snap.connectedHost = ""
        }
        snap.systemUp = Set(config.vpns.filter(\.isSystemVPN).compactMap { profile -> String? in
            guard systemVPNStatus(profile.serviceName) == "Connected" else { return nil }
            return profile.serviceName
        })
        snap.routePresent = routePresent(config.routeMarker)
        snap.gatewayReachable = ping ? self.ping(config.pingHost) : false
        if snap.processAlive && snap.routePresent && snap.gatewayReachable {
            snap.phase = .up
        } else if snap.processAlive {
            snap.phase = .degraded
        } else {
            snap.phase = .down
        }
        return snap
    }

    private static func tunnelSnapshot(config: AppConfig, procs: [Proc]) -> TunnelSnapshot {
        var snap = TunnelSnapshot()
        snap.jump = config.jumpHost
        snap.autosshInstalled = FileManager.default.isExecutableFile(atPath: config.autosshPath)
        snap.identityExists = FileManager.default.isReadableFile(atPath: PathExpander.expand(config.identityFile))
        snap.autosshRunning = autosshAlive(config: config, procs: procs)
        snap.runningJumpHosts = config.jumps.map(\.host).filter { host in
            procs.contains { $0.command.contains("autossh") && $0.command.contains(host) }
        }
        snap.watchFlag = flag(config.tunnelWatchdogFile)
        let shell = procs.contains { isShellWatchdog($0.command, marker: "_tunnel_watchdog") }
        snap.watch = classifyWatch(flag: snap.watchFlag, shell: shell, serviceAlive: serviceAlive())

        snap.ports = config.forwards.map { forward in
            let listening = !listeners(forward.localPort).isEmpty
            return PortStatus(
                name: forward.name,
                localPort: forward.localPort,
                target: forward.target,
                browseLabel: forward.browseLabel,
                browseURL: forward.browseURL?.absoluteString ?? "http://127.0.0.1:\(forward.localPort)/",
                enabled: forward.enabled,
                listening: listening,
                httpOK: forwardUp(forward, listening: listening)
            )
        }.sorted { $0.localPort < $1.localPort }
        let wanted = snap.ports.filter(\.enabled)
        let ok = wanted.filter(\.httpOK).count
        if wanted.isEmpty {
            snap.phase = .down
        } else if ok == wanted.count {
            snap.phase = .up
        } else if ok > 0 || snap.autosshRunning {
            snap.phase = .degraded
        } else {
            snap.phase = .down
        }
        return snap
    }

    // MARK: - VPN process

    private enum VPNStart {
        case connected(pid: Int32, seconds: Int)
        case degraded
        case failed
    }

    private static func primaryProfile(in config: AppConfig) -> VPNProfile {
        config.vpns.first { $0.id == VPNProfile.primary }
            ?? config.vpns.first { $0.isOpenConnect }
            ?? VPNProfile(id: VPNProfile.primary, name: "VPN", credentialFile: config.credentialFile)
    }

    private static func startOpenConnect(_ config: AppConfig, profile: VPNProfile) -> VPNStart {
        guard FileManager.default.isExecutableFile(atPath: config.openconnectPath) else {
            emit(tr("找不到 \(config.openconnectPath)", "\(config.openconnectPath) not found"))
            return .failed
        }
        guard let credential = Credentials.load(file: profile.credentialFile) else {
            emit(tr("\(profile.credentialFile) 缺少 host、user 或 password", "\(profile.credentialFile) is missing host, user or password"))
            return .failed
        }
        let pidPath = vpnPidFile(for: profile, config: config)
        let logPath = vpnLogFile(for: profile, config: config)
        try? FileManager.default.removeItem(atPath: pidPath)
        if profile.id == VPNProfile.primary {
            try? PathExpander.expand(profile.credentialFile).write(toFile: ConfigStore.activeCredentialPath, atomically: true, encoding: .utf8)
        }
        // --passwd-on-stdin 读的是标准输入的第一行，用户名已经由 --user 给了。
        let payload = Data("\(credential.password)\n".utf8)
        emitLog(logPath, tr("开始连接 \(profile.name)", "Connecting \(profile.name)"))
        let resolve: String?
        switch VPNEndpoint.resolve(credential.host, log: { emitLog(logPath, $0) }) {
        case .system: resolve = nil
        case .override(let mapping): resolve = mapping
        case .unavailable:
            emitLog(logPath, tr("VPN 域名返回虚拟 IP，物理网络 DNS 未返回可用地址。请检查网络或在代理中排除此域名。",
                                "VPN hostname returned a fake IP and physical DNS provided no usable address. Check connectivity or exclude this hostname from fake DNS."))
            return .failed
        }
        let result = Shell.run(
            config.openconnectPath,
            openConnectArguments(
                host: credential.host,
                user: credential.user,
                pidFile: pidPath,
                timeout: config.reconnectTimeout,
                vpnProtocol: profile.effectiveProtocol,
                serverCert: profile.serverCert,
                script: vpncWrapperScript(config: config, logPath: logPath),
                resolve: resolve
            ),
            stdin: payload,
            sudo: true,
            timeout: 25,
            appendLog: logPath,
            environment: ["LC_MESSAGES": "C"]
        )
        let isPrimary = profile.id == VPNProfile.primary
        if result.code != 0 && openConnectPID(for: profile, config: config, procs: Shell.processes()) == nil {
            let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if !detail.isEmpty { emit(Redact.line(detail)) }
            return .failed
        }
        let waitSeconds = isPrimary ? 20.0 : 6.0
        let deadline = Date().addingTimeInterval(waitSeconds)
        var seconds = 0
        while Date() < deadline {
            sleep(1)
            seconds += 1
            let procs = Shell.processes()
            if let pid = openConnectPID(for: profile, config: config, procs: procs) {
                if !isPrimary || routePresent(config.routeMarker) {
                    return .connected(pid: pid, seconds: seconds)
                }
            }
        }
        if openConnectPID(for: profile, config: config, procs: Shell.processes()) != nil {
            return isPrimary ? .degraded : .connected(pid: readPID(pidPath) ?? 0, seconds: seconds)
        }
        return .failed
    }

    private static func stopOpenConnect(profile: VPNProfile, config: AppConfig) {
        let pidPath = vpnPidFile(for: profile, config: config)
        let matches = matchingOpenConnectProcesses(for: profile, config: config, procs: Shell.processes())
        var pids = Set(matches.map(\.pid))
        if let pid = readPID(pidPath) {
            pids.insert(pid)
        }
        for pid in pids where pid != getpid() {
            signal(pid, sudo: true)
        }
        let deadline = Date().addingTimeInterval(4)
        while Date() < deadline {
            let alive = matchingOpenConnectProcesses(for: profile, config: config, procs: Shell.processes())
            if alive.isEmpty { break }
            sleep(0.3)
        }
        for proc in matchingOpenConnectProcesses(for: profile, config: config, procs: Shell.processes()) where proc.pid != getpid() {
            signal(proc.pid, sudo: true, force: true)
        }
        try? FileManager.default.removeItem(atPath: pidPath)
        if FileManager.default.fileExists(atPath: pidPath), SudoPath.allowed(pidPath) {
            _ = Shell.run("/bin/rm", ["-f", pidPath], sudo: true, timeout: 8)
        }
    }

    private static func processAlive(config: AppConfig, procs: [Proc]) -> Bool {
        openConnectPID(for: primaryProfile(in: config), config: config, procs: procs) != nil
    }

    static func openConnectPID(for profile: VPNProfile, config: AppConfig, procs: [Proc]) -> Int32? {
        guard profile.isOpenConnect else { return nil }
        let pidPath = vpnPidFile(for: profile, config: config)
        if let pid = readPID(pidPath), procs.contains(where: { $0.pid == pid && isOpenConnect($0.command) }) {
            return pid
        }
        return matchingOpenConnectProcesses(for: profile, config: config, procs: procs).first?.pid
    }

    private static func matchingOpenConnectProcesses(for profile: VPNProfile, config: AppConfig, procs: [Proc]) -> [Proc] {
        let pidPath = vpnPidFile(for: profile, config: config)
        let candidates = openConnectProcesses(in: procs)
        let byPidFile = candidates.filter { $0.command.contains("--pid-file=\(pidPath)") }
        if !byPidFile.isEmpty { return byPidFile }
        let hostKey = Credentials.load(file: profile.credentialFile).map { vpnHostKey($0.host) } ?? ""
        if !hostKey.isEmpty {
            return candidates.filter { proc in
                guard let live = hostInOpenConnect(proc.command) else { return false }
                return live == hostKey
            }
        }
        return []
    }

    static func runningVPNHost() -> String {
        let config = ConfigStore.load()
        let procs = Shell.processes()
        let primary = primaryProfile(in: config)
        guard let pid = openConnectPID(for: primary, config: config, procs: procs),
              let proc = procs.first(where: { $0.pid == pid }) else {
            return ""
        }
        return hostInOpenConnect(proc.command) ?? ""
    }

    static func hostInOpenConnect(_ command: String) -> String? {
        let tokens = command.split(separator: " ", omittingEmptySubsequences: true)
        guard tokens.count > 1 else { return nil }
        for token in tokens.dropFirst() {
            let text = String(token)
            if text.hasPrefix("-") { continue }
            return vpnHostKey(text)
        }
        return nil
    }

    /// 命令行第一个词的文件名。用它判断「是不是这个程序」，不看参数里碰巧出现的字符串。
    static func executableName(_ command: String) -> String {
        let first = command.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init) ?? ""
        return (first as NSString).lastPathComponent
    }

    static func isOpenConnect(_ command: String) -> Bool {
        executableName(command) == "openconnect" && command.contains("--protocol=")
    }

    /// 凭据里可能是完整 URL，进程里可能有或没有端口，比较时去掉协议和路径，保留 :port 并转小写。
    static func vpnHostKey(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let schemeRange = text.range(of: "://") {
            text = String(text[schemeRange.upperBound...])
        }
        if let slash = text.firstIndex(of: "/") {
            text = String(text[..<slash])
        }
        return text.lowercased()
    }

    private static func openConnectProcesses(in procs: [Proc]? = nil) -> [Proc] {
        let list = procs ?? Shell.processes()
        return list.filter { isOpenConnect($0.command) }
    }

    // MARK: - Tunnel process

    private static func startAutossh(_ config: AppConfig, forwards: [Forward]? = nil) -> Bool {
        let chosen = forwards ?? config.forwards.filter(\.enabled)
        guard !chosen.isEmpty else {
            emit(tr("没有要连接的转发", "No forwards to connect"))
            return false
        }
        guard FileManager.default.isExecutableFile(atPath: config.autosshPath) else {
            emit(tr("找不到 \(config.autosshPath)", "\(config.autosshPath) not found"))
            return false
        }
        let identity = chosen.first.map { config.jump(for: $0).identityFile } ?? config.identityFile
        let key = PathExpander.expand(identity)
        guard FileManager.default.isReadableFile(atPath: key) else {
            emit(tr("读不到密钥 \(identity)", "Can't read key \(identity)"))
            return false
        }
        // 同一条转发只留一个 autossh：不管是哪条路径走到这里，先清掉旧的再起。
        for forward in chosen {
            killCarriers(spec: forward.spec, config: config)
        }
        emitLog(config.tunnelLogFile, tr("开始连接 \(chosen.map(\.name).joined(separator: "、"))", "Connecting \(chosen.map(\.name).joined(separator: ", "))"))
        let result = Shell.run(
            config.autosshPath,
            autosshArguments(config: config, forwards: chosen),
            sudo: true,
            timeout: 20
        )
        if result.ok { return true }
        let detail = (result.stderr.isEmpty ? result.stdout : result.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
        if !detail.isEmpty { emit(detail) }
        return autosshAlive(config: config, procs: Shell.processes())
    }

    private static func stopTunnelProcesses(_ config: AppConfig) {
        let procs = Shell.processes()
        for proc in procs where isOurAutossh(proc, config: config) || isOurForwardingSSH(proc, config: config) {
            signal(proc.pid, sudo: true)
        }
        sleep(1)
        let rest = Shell.processes()
        for proc in rest where isOurAutossh(proc, config: config) || isOurForwardingSSH(proc, config: config) {
            signal(proc.pid, sudo: true, force: true)
        }
        for forward in config.forwards {
            let owned = ownedListeners(forward.localPort, config: config, procs: rest)
            for pid in owned.ours {
                signal(pid, sudo: true, force: true)
            }
            if let pid = owned.foreign.first {
                emit(tr("\(forward.name) 的端口 \(forward.localPort) 被别的程序占着（PID \(pid)），没有动它", "Port \(forward.localPort) for \(forward.name) is held by another program (PID \(pid)); left it alone"))
            }
        }
    }

    private static func stopForward(_ config: AppConfig, _ forward: Forward, restoreOthers: Bool) {
        killCarriers(spec: forward.spec, config: config)
        let owned = ownedListeners(forward.localPort, config: config, procs: Shell.processes())
        for pid in owned.ours {
            signal(pid, sudo: true, force: true)
        }
        if let pid = owned.foreign.first {
            emit(tr("\(forward.name) 的端口 \(forward.localPort) 被别的程序占着（PID \(pid)），没有动它", "Port \(forward.localPort) for \(forward.name) is held by another program (PID \(pid)); left it alone"))
        }
        if restoreOthers {
            restoreEnabled(config, except: [forward.localPort])
        }
    }

    /// except 里的端口刚被调用方处理过，autossh -f 立刻返回而端口还没监听，不能当成「没起来」再拉一遍。
    private static func restoreEnabled(_ config: AppConfig, except: Set<Int>) {
        let procs = Shell.processes()
        for forward in config.forwards where forward.enabled && !except.contains(forward.localPort) {
            // autossh 自己会重试；已经有进程在管这条转发，再起一个只会叠加。
            if !carriers(spec: forward.spec, config: config, procs: procs).isEmpty { continue }
            if listeners(forward.localPort).isEmpty {
                emit(tr("重新连接 \(forward.name)", "Reconnecting \(forward.name)"))
                _ = startAutossh(config, forwards: [forward])
            }
        }
    }

    /// 承载这条转发的进程：带 -L spec 的 ssh 子进程，以及它们的 autossh 父进程。
    /// `autossh -f` 之后父进程的命令行里没有 -L 参数，只认命令行会漏掉父进程，
    /// 父进程不死，ssh 杀一次它就拉一次，隧道进程就越攒越多。
    static func carriers(spec: String, config: AppConfig, procs: [Proc]) -> [Proc] {
        let children = procs.filter { isOurForwardingSSH($0, config: config) && $0.command.contains(spec) }
        let parents = Set(children.map(\.ppid))
        let wrappers = procs.filter { isOurAutossh($0, config: config) && (parents.contains($0.pid) || $0.command.contains(spec)) }
        var seen = Set<Int32>()
        return (wrappers + children).filter { seen.insert($0.pid).inserted }
    }

    /// 先停父进程，再停子进程，宽限一秒后还活着的用 SIGKILL。
    private static func killCarriers(spec: String, config: AppConfig) {
        let first = carriers(spec: spec, config: config, procs: Shell.processes())
        guard !first.isEmpty else { return }
        for proc in first { signal(proc.pid, sudo: true) }
        sleep(1)
        for proc in carriers(spec: spec, config: config, procs: Shell.processes()) {
            signal(proc.pid, sudo: true, force: true)
        }
    }

    private static func ensureJump(_ config: AppConfig, jump: Jump? = nil, startVPNIfNeeded: Bool) -> Bool {
        let target = jump ?? config.primaryJump
        emit(tr("检查跳板机连通性", "Checking the jump host"))
        if jumpReachable(config, jump: target, timeout: 5) {
            emit(tr("跳板机可达", "Jump host is reachable"))
            return true
        }
        emit(tr("跳板机不可达，先连接 VPN", "Jump host unreachable, connecting VPN first"))
        guard startVPNIfNeeded else {
            emit(tr("已取消连接隧道", "Tunnel connection cancelled"))
            return false
        }
        let owner = config.vpn(for: target)
        let targetVPN = owner.isOpenConnect ? owner : primaryProfile(in: config)
        if openConnectPID(for: targetVPN, config: config, procs: Shell.processes()) == nil {
            if targetVPN.id == VPNProfile.primary {
                stopShellWatchdog("_vpn_watchdog")
            }
            switch startOpenConnect(config, profile: targetVPN) {
            case .connected(let pid, let seconds):
                emit(tr("\(targetVPN.name) 已连接（PID \(pid)，\(seconds) 秒）", "\(targetVPN.name) connected (PID \(pid), \(seconds)s)"))
                arrangeWatch(for: targetVPN, config: config, procs: Shell.processes(), enable: Prefs.vpnAutoReconnect, takeOver: true)
            case .degraded:
                emit(tr("\(targetVPN.name) 进程在，但路由未确认，继续等跳板机", "\(targetVPN.name) process is up but the route isn't confirmed; still waiting for the jump host"))
            case .failed:
                emit(tr("\(targetVPN.name) 没连上，隧道中止", "\(targetVPN.name) didn't connect, tunnel aborted"))
                emit(logTail(vpnLogFile(for: targetVPN, config: config)))
                return false
            }
        }
        emit(tr("等待跳板机，最多 30 秒", "Waiting for the jump host, up to 30 seconds"))
        guard waitForJump(config, jump: target, seconds: 30) else {
            emit(tr("30 秒内跳板机仍不可达", "Jump host still unreachable after 30 seconds"))
            return false
        }
        emit(tr("跳板机已可达", "Jump host is now reachable"))
        return true
    }

    /// 本应用起的 autossh / ssh 都带 `-E <隧道日志>`，用它认「自己的」进程，
    /// 手动开的 ssh -L 或别的程序不会被误杀。
    private static func hasOurLogMarker(_ command: String, config: AppConfig) -> Bool {
        command.contains("-E \(PathExpander.expand(config.tunnelLogFile))")
    }

    static func isOurAutossh(_ proc: Proc, config: AppConfig) -> Bool {
        executableName(proc.command) == "autossh" && hasOurLogMarker(proc.command, config: config)
    }

    /// autossh 拉起的 ssh 子进程。
    static func isOurForwardingSSH(_ proc: Proc, config: AppConfig) -> Bool {
        executableName(proc.command) == "ssh" && proc.command.contains("-L") && hasOurLogMarker(proc.command, config: config)
    }

    /// 端口上的监听者里，只有我们自己的隧道进程才会被结束。别的程序占着端口，只提示不动手。
    private static func ownedListeners(_ port: Int, config: AppConfig, procs: [Proc]) -> (ours: [Int32], foreign: [Int32]) {
        var ours: [Int32] = []
        var foreign: [Int32] = []
        for pid in listeners(port) {
            if let proc = procs.first(where: { $0.pid == pid }), isOurAutossh(proc, config: config) || isOurForwardingSSH(proc, config: config) {
                ours.append(pid)
            } else {
                foreign.append(pid)
            }
        }
        return (ours, foreign)
    }

    private static func autosshAlive(config: AppConfig, procs: [Proc]) -> Bool {
        procs.contains { isOurAutossh($0, config: config) }
    }

    private static func jumpReachable(_ config: AppConfig, jump: Jump? = nil, timeout: Int) -> Bool {
        let target = jump ?? config.primaryJump
        let result = Shell.run(
            "/usr/bin/ssh",
            [
                "-i", PathExpander.expand(target.identityFile),
                "-o", "ConnectTimeout=\(timeout)",
                "-o", "BatchMode=yes",
                "-o", "StrictHostKeyChecking=accept-new",
                target.host,
                "true",
            ],
            timeout: Double(timeout) + 2
        )
        return result.ok
    }

    private static func waitForJump(_ config: AppConfig, jump: Jump? = nil, seconds: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if jumpReachable(config, jump: jump, timeout: 3) { return true }
            let remain = deadline.timeIntervalSinceNow
            if remain <= 0 { break }
            sleep(min(3, remain))
        }
        return false
    }

    private static func waitForPorts(_ config: AppConfig, seconds: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if tunnelHealthy(config: config) { return true }
            sleep(1)
        }
        return tunnelHealthy(config: config)
    }

    private static func waitForForward(_ forward: Forward, seconds: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if forwardUp(forward) { return true }
            sleep(1)
        }
        return forwardUp(forward)
    }

    private static func occupiedPort(_ config: AppConfig) -> (port: Int, pid: Int32)? {
        for forward in config.forwards {
            if let pid = listeners(forward.localPort).first {
                return (forward.localPort, pid)
            }
        }
        return nil
    }

    // MARK: - Probes

    private static func routePresent(_ marker: String) -> Bool {
        let result = Shell.run("/usr/sbin/netstat", ["-rn"], timeout: 8)
        return result.stdout.contains(marker)
    }

    /// 写成 `主机:端口` 就测 TCP 连得上，否则 ping。公司网关常常不回 ICMP，
    /// 测跳板机的 22 端口（和原来的脚本一致）更可靠。
    static func tcpTarget(_ raw: String) -> (host: String, port: Int)? {
        guard let colon = raw.lastIndex(of: ":"), !raw.contains("]") else { return nil }
        let host = String(raw[..<colon])
        guard !host.isEmpty, let port = Int(raw[raw.index(after: colon)...]), (1...65535).contains(port) else { return nil }
        return (host, port)
    }

    private static func ping(_ host: String) -> Bool {
        if let target = tcpTarget(host) {
            return Shell.run("/usr/bin/nc", ["-z", "-w", "3", target.host, String(target.port)], timeout: 6).ok
        }
        let result = Shell.run("/sbin/ping", ["-c", "1", "-W", "3000", "-t", "4", host], timeout: 6)
        return result.ok
    }

    private static func forwardUp(_ forward: Forward, listening: Bool? = nil) -> Bool {
        switch forward.check {
        case .http: return httpUp(forward.localPort)
        case .tcp: return listening ?? tcpUp(forward.localPort)
        }
    }

    /// 转发的健康检查超时，和 VPN 检查间隔的默认值保持一致，不单独做成配置。
    private static let forwardCheckTimeout: TimeInterval = 15

    /// `tcp` 只看本地端口有没有人在听，绝不真的去连一次。
    /// `nc -z` 会经 ssh -L 建一条到目标的 TCP 连接然后立刻断掉：HTTP 服务无所谓，
    /// 但 MySQL 会把它记成一次没完成握手的连接（max_connect_errors），守护每 5 秒
    /// 探一次，几分钟就能把跳板机的 IP 封掉（1129 Host ... is blocked）。
    /// autossh 挂了本地监听也就没了，所以看监听和原来 `nc -z` 得到的信号一样。
    private static func tcpUp(_ port: Int) -> Bool {
        !listeners(port).isEmpty
    }

    private static func httpUp(_ port: Int) -> Bool {
        let result = Shell.run(
            "/usr/bin/curl",
            ["-s", "-o", "/dev/null", "--max-time", String(Int(forwardCheckTimeout)), "http://127.0.0.1:\(port)/"],
            timeout: forwardCheckTimeout + 2
        )
        return result.ok
    }

    static func listeners(_ port: Int) -> [Int32] {
        let result = Shell.run(
            "/usr/sbin/lsof",
            ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-t"],
            sudo: true,
            timeout: 8
        )
        return result.stdout.split(whereSeparator: \.isNewline).compactMap {
            Int32($0.trimmingCharacters(in: .whitespaces))
        }
    }

    // MARK: - Watchdogs

    private static func arrangeWatch(for profile: VPNProfile, config: AppConfig, procs: [Proc], enable: Bool, takeOver: Bool) {
        guard enable else { return }
        if profile.id == VPNProfile.primary {
            arrangeVPNWatch(config: config, procs: procs, enable: enable, takeOver: takeOver)
            return
        }
        writeFlag(vpnWatchdogFile(for: profile, config: config), true)
        startServiceIfNeeded()
        emit(tr("\(profile.name) 自动重连由本应用负责", "\(profile.name) auto-reconnect is handled by this app"))
    }

    private static func arrangeVPNWatch(config: AppConfig, procs: [Proc], enable: Bool, takeOver: Bool) {
        guard enable else { return }
        let shell = procs.contains { isShellWatchdog($0.command, marker: "_vpn_watchdog") } || shellWatchdogAlive("_vpn_watchdog")
        if shell && !takeOver {
            emit(tr("自动重连仍由终端守护负责", "Auto-reconnect is still handled by the terminal watchdog"))
            return
        }
        if shell { stopShellWatchdog("_vpn_watchdog") }
        writeFlag(config.vpnWatchdogFile, true)
        startServiceIfNeeded()
        emit(tr("VPN 自动重连由本应用负责", "VPN auto-reconnect is handled by this app"))
    }

    private static func arrangeTunnelWatch(config: AppConfig, procs: [Proc], enable: Bool, takeOver: Bool) {
        guard enable else { return }
        let shell = procs.contains { isShellWatchdog($0.command, marker: "_tunnel_watchdog") } || shellWatchdogAlive("_tunnel_watchdog")
        if shell && !takeOver {
            emit(tr("隧道自动重连仍由终端守护负责", "Tunnel auto-reconnect is still handled by the terminal watchdog"))
            return
        }
        if shell { stopShellWatchdog("_tunnel_watchdog") }
        writeFlag(config.tunnelWatchdogFile, true)
        startServiceIfNeeded()
        emit(tr("隧道自动重连由本应用负责", "Tunnel auto-reconnect is handled by this app"))
    }

    private static func healIfNeeded(vpn: VPNSnapshot, tunnel: TunnelSnapshot) {
        guard ConfigStore.wanted else { return }
        let config = ConfigStore.load()
        let vpnNeeds = vpn.watchFlag && vpn.watch != .shell && vpn.watch != .both
        let extraVPNNeeds = config.vpns.contains { profile in
            profile.isOpenConnect && profile.id != VPNProfile.primary && flag(vpnWatchdogFile(for: profile, config: config))
        }
        let tunnelNeeds = tunnel.watchFlag && tunnel.watch != .shell && tunnel.watch != .both
        guard vpnNeeds || extraVPNNeeds || tunnelNeeds else { return }
        guard !serviceAlive() else { return }
        ensureService()
    }

    private static func startServiceIfNeeded() {
        ConfigStore.setWanted(true)
        guard !serviceAlive() else { return }
        guard let executable = Bundle.main.executableURL else {
            emit(tr("找不到应用自己的可执行文件，没能拉起后台守护", "Can't find the app's own executable, so the background service wasn't started"))
            return
        }
        do {
            _ = try Spawn.launch(
                executable: executable,
                arguments: ["--service"],
                logPath: ConfigStore.serviceLogPath,
                environment: ProcessInfo.processInfo.environment
            )
            let deadline = Date().addingTimeInterval(2)
            while Date() < deadline && !serviceAlive() {
                Thread.sleep(forTimeInterval: 0.1)
            }
            emit(serviceAlive() ? tr("后台守护已启动", "Background service started") : tr("后台守护已拉起，但还没确认 pid", "Background service launched, but its pid isn't confirmed yet"))
        } catch {
            emit(tr("后台守护启动失败：\(error.localizedDescription)", "Background service failed to start: \(error.localizedDescription)"))
        }
    }

    static func stopShellWatchdog(_ marker: String) {
        func matching() -> [Proc] {
            Shell.processes().filter { isShellWatchdog($0.command, marker: marker) }
        }
        for proc in matching() {
            signal(proc.pid, sudo: false)
        }
        sleep(0.4)
        for proc in matching() {
            signal(proc.pid, sudo: true, force: true)
        }
    }

    private static func shellWatchdogAlive(_ marker: String) -> Bool {
        Shell.processes().contains { isShellWatchdog($0.command, marker: marker) }
    }

    private static func syncWanted(config: AppConfig) {
        let anyVPN = config.vpns.contains { profile in
            profile.isOpenConnect && flag(vpnWatchdogFile(for: profile, config: config))
        }
        if !anyVPN && !flag(config.tunnelWatchdogFile) {
            ConfigStore.setWanted(false)
        }
    }

    static func writeFlag(_ path: String, _ on: Bool) {
        let expanded = PathExpander.expand(path)
        if on {
            FileManager.default.createFile(atPath: expanded, contents: Data())
        } else {
            try? FileManager.default.removeItem(atPath: expanded)
        }
    }

    private static func readPID(_ path: String) -> Int32? {
        let expanded = PathExpander.expand(path)
        guard let text = Shell.readSmall(expanded) else { return nil }
        return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func signal(_ pid: Int32, sudo: Bool, force: Bool = false) {
        guard pid > 0, pid != getpid() else { return }
        let args = force ? ["-9", String(pid)] : [String(pid)]
        _ = Shell.run("/bin/kill", args, sudo: sudo, timeout: 8)
    }

    private static func logTail(_ path: String) -> String {
        let text = Shell.tail(path: PathExpander.expand(path), lines: 8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? tr("日志是空的", "The log is empty") : text
    }

    static func emit(_ message: String) {
        let safe = Redact.line(message).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !safe.isEmpty else { return }
        for line in safe.split(separator: "\n", omittingEmptySubsequences: true) {
            let text = Redact.line(String(line))
            JournalStore.shared.add(text)
            if AppRuntime.isService {
                print(text)
                fflush(stdout)
            }
        }
    }

    static func emitLog(_ file: String, _ message: String) {
        emit(message)
        let line = "[\(Timestamp.now())] \(Redact.line(message))\n"
        Shell.append(path: PathExpander.expand(file), text: line)
    }

    private static func sleep(_ seconds: TimeInterval) {
        guard seconds > 0 else { return }
        Thread.sleep(forTimeInterval: seconds)
    }
}
