import Darwin
import Foundation

enum AppRuntime {
    nonisolated(unsafe) static var isService = false
}

enum SpawnError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}

enum Spawn {
    static func launch(executable: URL, arguments: [String], logPath: String, environment: [String: String]) throws -> pid_t {
        ConfigStore.ensureDir()
        if !FileManager.default.fileExists(atPath: logPath) {
            FileManager.default.createFile(atPath: logPath, contents: nil)
        }

        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else { throw SpawnError.message(tr("无法初始化进程属性", "Couldn't initialize process attributes")) }
        defer { posix_spawnattr_destroy(&attr) }
        let flagResult = posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID))
        if flagResult != 0 {
            throw SpawnError.message(tr("无法脱离会话：\(String(cString: strerror(flagResult)))", "Couldn't detach from the session: \(String(cString: strerror(flagResult)))"))
        }

        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw SpawnError.message(tr("无法初始化文件动作", "Couldn't initialize file actions")) }
        defer { posix_spawn_file_actions_destroy(&actions) }

        let logfd = Darwin.open(logPath, Darwin.O_CREAT | Darwin.O_WRONLY | Darwin.O_APPEND, 0o644)
        if logfd >= 0 {
            _ = posix_spawn_file_actions_adddup2(&actions, logfd, STDOUT_FILENO)
            _ = posix_spawn_file_actions_adddup2(&actions, logfd, STDERR_FILENO)
        }
        _ = posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", Darwin.O_RDONLY, 0)

        let argvStrings = [executable.path] + arguments
        let argvPointers = argvStrings.map { strdup($0) }
        defer { argvPointers.forEach { free($0) } }
        var argv = argvPointers.map { UnsafeMutablePointer($0) } + [nil]

        let envStrings = environment.map { "\($0.key)=\($0.value)" }
        let envPointers = envStrings.map { strdup($0) }
        defer { envPointers.forEach { free($0) } }
        var envp = envPointers.map { UnsafeMutablePointer($0) } + [nil]

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executable.path, &actions, &attr, &argv, &envp)
        if logfd >= 0 { Darwin.close(logfd) }
        guard rc == 0 else {
            throw SpawnError.message(String(cString: strerror(rc)))
        }
        return pid
    }
}

final class ServiceControl: @unchecked Sendable {
    static let shared = ServiceControl()
    private let lock = NSLock()
    private var flag = false

    /// 信号处理在另一个队列里写，主循环里读。
    var stop: Bool {
        get { lock.lock(); defer { lock.unlock() }; return flag }
        set { lock.lock(); flag = newValue; lock.unlock() }
    }
}

enum Service {
    static func run() {
        AppRuntime.isService = true
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        term.setEventHandler { ServiceControl.shared.stop = true }
        term.resume()
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        interrupt.setEventHandler { ServiceControl.shared.stop = true }
        interrupt.resume()

        ConfigStore.ensureDir()
        let pidPath = ConfigStore.servicePIDPath
        try? String(getpid()).write(toFile: pidPath, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: pidPath) }
        Engine.emit(tr("后台守护开始 pid=\(getpid())", "Background service started pid=\(getpid())"))

        var lastVPN = Date.distantPast
        var lastTunnel = Date.distantPast
        var vpnFails = 0
        var tunnelFails = 0
        // 连续重连的次数和下一次最早允许重连的时间。健康一次就清零。
        var vpnRestarts = 0
        var tunnelRestarts = 0
        var vpnNotBefore = Date.distantPast
        var tunnelNotBefore = Date.distantPast
        var extraLastCheck: [UUID: Date] = [:]
        var extraFails: [UUID: Int] = [:]
        var extraRestarts: [UUID: Int] = [:]
        var extraNotBefore: [UUID: Date] = [:]
        var idleSince: Date?

        // 配置按修改时间缓存，文件没动就不用每秒重新读盘解码。
        var cachedConfig: AppConfig?
        var cachedStamp: Date?
        func currentConfig() -> AppConfig? {
            let stamp = (try? FileManager.default.attributesOfItem(atPath: ConfigStore.file.path))?[.modificationDate] as? Date
            if let cachedConfig, let stamp, stamp == cachedStamp { return cachedConfig }
            if ConfigStore.isCorrupt { return nil }
            let config = ConfigStore.load()
            cachedConfig = config
            cachedStamp = stamp
            return config
        }

        // 一轮检查。返回 true 表示该退出了。
        func tick() -> Bool {
            Thread.sleep(forTimeInterval: 1)
            if ServiceControl.shared.stop { return true }
            // 配置读不了就什么都不做：用默认值去「修复」只会把连接弄坏。
            guard let config = currentConfig() else { return false }
            let now = Date()
            let vpnFlag = Engine.flag(config.vpnWatchdogFile)
            let extraVPNs = config.vpns.filter { profile in
                profile.isOpenConnect
                    && profile.id != VPNProfile.primary
                    && Engine.flag(Engine.vpnWatchdogFile(for: profile, config: config))
            }
            let tunnelFlag = Engine.flag(config.tunnelWatchdogFile)
            let interval = Double(max(config.vpnWatchdogInterval, 5))
            let vpnDue = vpnFlag && now.timeIntervalSince(lastVPN) >= interval
            let extraDue = extraVPNs.filter { now.timeIntervalSince(extraLastCheck[$0.id] ?? .distantPast) >= interval }
            let tunnelDue = tunnelFlag && now.timeIntervalSince(lastTunnel) >= Double(max(config.tunnelWatchdogInterval, 5))

            if !vpnFlag && extraVPNs.isEmpty && !tunnelFlag {
                if idleSince == nil { idleSince = now }
                if let idleSince, now.timeIntervalSince(idleSince) > 3 {
                    Engine.emit(tr("守护标记已清除，后台服务退出", "Watchdog flags cleared, background service exiting"))
                    return true
                }
                return false
            }
            idleSince = nil
            // 每秒起一次 ps 太浪费，只在真要检查的时候才看进程。
            guard vpnDue || !extraDue.isEmpty || tunnelDue else { return false }
            let procs = Shell.processes()
            let shellVPN = procs.contains { Engine.isShellWatchdog($0.command, marker: "_vpn_watchdog") }
            let shellTunnel = procs.contains { Engine.isShellWatchdog($0.command, marker: "_tunnel_watchdog") }

            if vpnDue && !shellVPN {
                lastVPN = now
                let healthy = Engine.vpnHealthy(config: config, procs: procs)
                if healthy {
                    vpnFails = 0
                    vpnRestarts = 0
                    vpnNotBefore = .distantPast
                } else {
                    vpnFails += 1
                    Engine.emitLog(config.vpnLogFile, tr("VPN 健康检查失败（\(vpnFails)/\(config.vpnFailThreshold)）", "VPN health check failed (\(vpnFails)/\(config.vpnFailThreshold))"))
                    if Engine.shouldRestart(flag: true, shell: false, healthy: false, fails: vpnFails, threshold: config.vpnFailThreshold) {
                        if now < vpnNotBefore {
                            Engine.emitLog(config.vpnLogFile, tr("VPN 重连退避中，\(Int(vpnNotBefore.timeIntervalSince(now))) 秒后再试", "VPN reconnect backing off, retrying in \(Int(vpnNotBefore.timeIntervalSince(now)))s"))
                        } else {
                            Engine.restartVPNPreservingFlag(config: config)
                            vpnFails = 0
                            vpnRestarts += 1
                            vpnNotBefore = Date().addingTimeInterval(Engine.restartDelay(afterAttempts: vpnRestarts))
                            Thread.sleep(forTimeInterval: 10)
                        }
                    }
                }
            }

            for profile in extraDue {
                extraLastCheck[profile.id] = now
                let logPath = Engine.vpnLogFile(for: profile, config: config)
                if Engine.openConnectPID(for: profile, config: config, procs: procs) != nil {
                    extraFails[profile.id] = 0
                    extraRestarts[profile.id] = 0
                    extraNotBefore[profile.id] = .distantPast
                } else {
                    let fails = (extraFails[profile.id] ?? 0) + 1
                    extraFails[profile.id] = fails
                    Engine.emitLog(logPath, tr("\(profile.name) 健康检查失败（\(fails)/\(config.vpnFailThreshold)）", "\(profile.name) health check failed (\(fails)/\(config.vpnFailThreshold))"))
                    if Engine.shouldRestart(flag: true, shell: false, healthy: false, fails: fails, threshold: config.vpnFailThreshold) {
                        let notBefore = extraNotBefore[profile.id] ?? .distantPast
                        if now < notBefore {
                            Engine.emitLog(logPath, tr("\(profile.name) 重连退避中，\(Int(notBefore.timeIntervalSince(now))) 秒后再试", "\(profile.name) reconnect backing off, retrying in \(Int(notBefore.timeIntervalSince(now)))s"))
                        } else {
                            Engine.restartVPNProfilePreservingFlag(profile: profile, config: config)
                            extraFails[profile.id] = 0
                            let attempts = (extraRestarts[profile.id] ?? 0) + 1
                            extraRestarts[profile.id] = attempts
                            extraNotBefore[profile.id] = Date().addingTimeInterval(Engine.restartDelay(afterAttempts: attempts))
                            Thread.sleep(forTimeInterval: 5)
                        }
                    }
                }
            }

            if tunnelDue && !shellTunnel {
                lastTunnel = now
                let healthy = Engine.tunnelHealthy(config: config)
                if healthy {
                    tunnelFails = 0
                    tunnelRestarts = 0
                    tunnelNotBefore = .distantPast
                } else {
                    tunnelFails += 1
                    Engine.emitLog(config.tunnelLogFile, tr("隧道健康检查失败（\(tunnelFails)/\(config.tunnelFailThreshold)）", "Tunnel health check failed (\(tunnelFails)/\(config.tunnelFailThreshold))"))
                    if Engine.shouldRestart(flag: true, shell: false, healthy: false, fails: tunnelFails, threshold: config.tunnelFailThreshold) {
                        if now < tunnelNotBefore {
                            Engine.emitLog(config.tunnelLogFile, tr("隧道重连退避中，\(Int(tunnelNotBefore.timeIntervalSince(now))) 秒后再试", "Tunnel reconnect backing off, retrying in \(Int(tunnelNotBefore.timeIntervalSince(now)))s"))
                        } else {
                            Engine.restartTunnelPreservingFlag(config: config)
                            tunnelFails = 0
                            tunnelRestarts += 1
                            tunnelNotBefore = Date().addingTimeInterval(Engine.restartDelay(afterAttempts: tunnelRestarts))
                            Thread.sleep(forTimeInterval: 8)
                        }
                    }
                }
            }
            return false
        }

        // 这个循环一直不回 runloop，autorelease 对象不会自己释放，必须每轮手动清，
        // 否则后台服务跑几天内存会涨到 GB 级。
        while !ServiceControl.shared.stop {
            if autoreleasepool(invoking: tick) { break }
        }
    }
}
