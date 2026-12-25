import AppKit
import Foundation
import Observation

@MainActor
@Observable
final class AppModel {
    var vpn = VPNSnapshot()
    var tunnel = TunnelSnapshot()
    var journal: [String] = []
    var vpnLog = ""
    var vpnLogs: [UUID: String] = [:]
    var tunnelLog = ""
    var setupLog = ""
    var busy = false
    var busyLabel: String?
    var job: Job?
    /// Shadowrocket 等系统 VPN 的忙碌状态，不和公司 VPN、隧道互相卡住。
    private var systemBusy = false
    private var systemBusyLabel: String?
    var refreshingVisible = false
    var statusLine: String?
    var statusNonce = 0
    var checkedAt: Date?
    var config: AppConfig
    var configWarning: String?
    var loginMessage = ""

    private var started = false
    /// 每次启动只自动做一次，失败或取消后改用顶部提示里的按钮。
    private var autoInstallTried = false
    private var autoSudoTried = false
    private var refreshing = false
    private var journalTimer: Timer?

    init() {
        ConfigStore.ensureDir()
        if !FileManager.default.fileExists(atPath: ConfigStore.file.path) {
            config = AppConfig()
            try? ConfigStore.save(config)
        } else if var loaded = ConfigStore.loadIfValid() {
            if loaded.layoutVersion < AppConfig.layoutRevision {
                loaded.layout = loaded.defaultLayout().mapValues(LayoutPoint.init)
                loaded.layoutVersion = AppConfig.layoutRevision
                try? ConfigStore.save(loaded)
            }
            config = loaded
        } else {
            config = AppConfig()
            configWarning = tr("配置文件读不了，先按默认值显示。点保存才会覆盖原文件。", "Can't read the config file. Showing defaults for now; the original file is only overwritten when you click Save.")
        }
        AppLocator.model = self
    }

    var banner: Banner? {
        if let configWarning { return Banner(text: configWarning) }
        if vpn.phase == .checking { return nil }
        let missing = [
            vpn.openconnectInstalled ? nil : config.openconnectPath,
            tunnel.autosshInstalled ? nil : config.autosshPath,
        ].compactMap { $0 }
        if !missing.isEmpty {
            let names = missing.map { ($0 as NSString).lastPathComponent }.joined(separator: tr("、", ", "))
            guard let brew = Setup.brewPath() else {
                return Banner(text: tr("找不到 \(names)，需要先安装 Homebrew", "\(names) not found. Install Homebrew first"), action: .openHomebrew)
            }
            if !Setup.missingFormulas(config: config, brew: brew).isEmpty {
                return Banner(text: tr("找不到 \(names)", "\(names) not found"), action: .installDependencies)
            }
            return Banner(text: tr("找不到 \(missing.joined(separator: "、"))", "\(missing.joined(separator: ", ")) not found"))
        }
        if !vpn.sudoOK {
            let names = vpn.sudoMissing.map { ($0 as NSString).lastPathComponent }.joined(separator: tr("、", ", "))
            return Banner(text: tr("sudo 不能免密执行 \(names)，连接和断开会失败", "sudo can't run \(names) without a password, so connecting and disconnecting will fail"), action: .configureSudo)
        }
        if vpn.credentialOK == false && vpn.phase != .checking {
            return Banner(text: tr("读不到 \(config.credentialFile) 里的 host / user / password", "Can't read host / user / password from \(config.credentialFile)"))
        }
        return nil
    }

    func perform(_ action: SetupAction) {
        switch action {
        case .installDependencies:
            run(.setup, tr("正在用 Homebrew 安装依赖，可能要几分钟", "Installing dependencies with Homebrew. This may take a few minutes")) { Setup.installDependencies() }
        case .configureSudo:
            run(.setup, tr("正在配置免密 sudo，请在弹出的窗口里输入密码", "Setting up passwordless sudo. Enter your password in the dialog")) {
                switch Setup.installSudoers() {
                case .done: Engine.emit(tr("免密 sudo 已配置", "Passwordless sudo is set up"))
                case .cancelled: Engine.emit(tr("已取消，可以点顶部的「配置免密 sudo」重试", "Cancelled. Click \"Set up sudo\" at the top to try again"))
                case .failed(let reason): Engine.emit(reason)
                }
            }
        case .openHomebrew:
            if let url = URL(string: "https://brew.sh") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    /// 打开后自动补齐环境：先装依赖，再配免密 sudo（会弹一次系统密码框）。
    private func autoSetup() {
        guard configWarning == nil, !busy, vpn.phase != .checking else { return }
        if !autoInstallTried, let brew = Setup.brewPath(), !Setup.missingFormulas(config: config, brew: brew).isEmpty {
            autoInstallTried = true
            perform(.installDependencies)
            return
        }
        if !autoSudoTried, !vpn.sudoOK {
            autoSudoTried = true
            perform(.configureSudo)
        }
    }

    func start() {
        guard !started else { return }
        started = true
        AppLocator.model = self
        let timer = Timer(timeInterval: 0.4, repeats: true) { _ in
            let lines = JournalStore.shared.snapshot()
            Task { @MainActor in
                AppLocator.model?.applyJournal(lines)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        journalTimer = timer
        adoptSystemVPNs()
        Task { await refreshLoop() }
    }

    /// 系统里已经有的 Shadowrocket，以及 FortiClient SSL VPN 配置（迁移为原生 openconnect fortinet），补到图上。
    func adoptSystemVPNs() {
        var next = config
        var changed = false
        if Engine.systemVPNInstalled("Shadowrocket"), !next.vpns.contains(where: \.isShadowrocket) {
            next.vpns.append(VPNProfile(
                id: VPNProfile.shadowrocket,
                name: "Shadowrocket",
                credentialFile: "",
                kind: "shadowrocket",
                serviceName: "Shadowrocket"
            ))
            changed = true
        }
        if let ssl = FortiClient.sslProfiles().first {
            var certTarget: (UUID, String)?
            if let index = next.vpns.firstIndex(where: \.isForticlient) {
                let id = next.vpns[index].id
                next.vpns[index].kind = "openconnect"
                next.vpns[index].vpnProtocol = "fortinet"
                next.vpns[index].serviceName = ""
                next.vpns[index].credentialFile = FortiClient.credentialPath
                FortiClient.migrateCredentialIfNeeded(hostURL: ssl.hostURL)
                if ssl.warnInvalidCert && next.vpns[index].serverCert.isEmpty {
                    certTarget = (id, ssl.hostURL)
                }
                changed = true
            } else if !next.vpns.contains(where: { $0.id == VPNProfile.forticlient || $0.isFortinet }) {
                let profile = VPNProfile(
                    id: VPNProfile.forticlient,
                    name: ssl.name.isEmpty ? "FortiClient" : ssl.name,
                    credentialFile: FortiClient.credentialPath,
                    kind: "openconnect",
                    serviceName: "",
                    vpnProtocol: "fortinet",
                    serverCert: ""
                )
                FortiClient.migrateCredentialIfNeeded(hostURL: ssl.hostURL)
                next.vpns.append(profile)
                if ssl.warnInvalidCert {
                    certTarget = (profile.id, ssl.hostURL)
                }
                changed = true
            }
            if let (id, hostURL) = certTarget {
                DispatchQueue.global(qos: .utility).async {
                    guard let pin = FortiClient.fetchServerCertPin(host: hostURL) else { return }
                    ConfigStore.mutate { disk in
                        guard let idx = disk.vpns.firstIndex(where: { $0.id == id && $0.serverCert.isEmpty }) else { return }
                        disk.vpns[idx].serverCert = pin
                    }
                }
            }
        }
        if changed {
            try? save(config: next)
        }
    }

    func applyJournal(_ lines: [String]) {
        guard lines != journal else { return }
        journal = lines
    }

    func refresh(manual: Bool = false) async {
        if refreshing {
            if manual { post(tr("正在刷新，这一步还没结束", "Already refreshing")) }
            return
        }
        if busy {
            if manual { post(tr("\(busyLabel ?? "上一步")，这一步还没结束", "\(busyLabel ?? "The previous step") — still in progress")) }
            return
        }
        refreshing = true
        if manual {
            refreshingVisible = true
            post(tr("正在刷新", "Refreshing"))
            await Task.yield()
        }
        defer {
            refreshing = false
            refreshingVisible = false
        }
        let config = self.config
        let update: (VPNSnapshot, TunnelSnapshot, String, [UUID: String], String, String) = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let probed = Engine.probe()
                let vpnText = Redact.text(Shell.tail(path: PathExpander.expand(config.vpnLogFile), lines: 40))
                var logs: [UUID: String] = [:]
                for profile in config.vpns where profile.isOpenConnect {
                    logs[profile.id] = Redact.text(Shell.tail(path: Engine.vpnLogFile(for: profile, config: config), lines: 40))
                }
                let tunnelText = Redact.text(Shell.tail(path: PathExpander.expand(config.tunnelLogFile), lines: 40))
                let setupText = Shell.tail(path: Setup.logPath, lines: 80)
                continuation.resume(returning: (probed.0, probed.1, vpnText, logs, tunnelText, setupText))
            }
        }
        vpn = update.0
        tunnel = update.1
        vpnLog = update.2
        vpnLogs = update.3
        tunnelLog = update.4
        setupLog = update.5
        let now = Date()
        checkedAt = now
        if let loaded = ConfigStore.loadIfValid() {
            self.config = loaded
        }
        if manual {
            post(tr("已刷新 \(Self.clock.string(from: now))", "Refreshed at \(Self.clock.string(from: now))"))
        }
        autoSetup()
    }

    func connectVPN() { connectVPNProfile(VPNProfile.primary) }

    func connectVPNProfile(_ id: UUID) {
        let profile = config.vpns.first { $0.id == id }
        let name = profile?.name ?? "VPN"
        if profile?.isSystemVPN == true {
            let service = profile?.serviceName ?? name
            let kind = profile?.kind ?? ""
            run(.vpnConnect(id), tr("正在连接 \(name)", "Connecting \(name)"), systemVPN: true) {
                Engine.connectSystemVPN(service, label: name, kind: kind)
            }
            return
        }
        run(.vpnConnect(id), tr("正在连接 \(name)", "Connecting \(name)")) {
            Engine.connectVPNProfile(id, enableWatch: Prefs.vpnAutoReconnect, takeOverWatch: false)
        }
    }
    func disconnectVPN() { disconnectVPNProfile(VPNProfile.primary) }

    func disconnectVPNProfile(_ id: UUID) {
        if let profile = config.vpns.first(where: { $0.id == id }), profile.isSystemVPN {
            let service = profile.serviceName
            run(.vpnDisconnect(id), tr("正在断开 \(profile.name)", "Disconnecting \(profile.name)"), systemVPN: true) {
                Engine.disconnectSystemVPN(service, label: profile.name, kind: profile.kind)
            }
            return
        }
        let name = config.vpns.first { $0.id == id }?.name ?? "VPN"
        run(.vpnDisconnect(id), tr("正在断开 \(name)", "Disconnecting \(name)")) {
            Engine.disconnectVPNProfile(id)
        }
    }

    func restartVPN() { restartVPNProfile(VPNProfile.primary) }

    func openSystemVPNApp(_ id: UUID) {
        guard let profile = config.vpns.first(where: { $0.id == id }), profile.isSystemVPN else { return }
        run(.vpnOpenApp, tr("正在打开 \(profile.name)", "Opening \(profile.name)"), systemVPN: true) {
            Engine.openSystemVPNApp(kind: profile.kind, label: profile.name)
        }
    }

    func quitSystemVPNApp(_ id: UUID) {
        guard let profile = config.vpns.first(where: { $0.id == id }), profile.isSystemVPN else { return }
        run(.vpnQuitApp, tr("正在退出 \(profile.name)", "Quitting \(profile.name)"), systemVPN: true) {
            Engine.quitSystemVPNApp(service: profile.serviceName, kind: profile.kind, label: profile.name)
        }
    }

    func restartVPNProfile(_ id: UUID) {
        let profile = config.vpns.first { $0.id == id }
        let name = profile?.name ?? "VPN"
        if profile?.isSystemVPN == true {
            let service = profile?.serviceName ?? name
            let kind = profile?.kind ?? ""
            run(.vpnRestart(id), tr("正在重启 \(name)", "Restarting \(name)"), systemVPN: true) {
                Engine.restartSystemVPN(service, label: name, kind: kind)
            }
            return
        }
        run(.vpnRestart(id), tr("正在重启 \(name)", "Restarting \(name)")) {
            Engine.restartVPNProfile(id, enableWatch: Prefs.vpnAutoReconnect)
        }
    }

    func setVPNProfileWatch(_ id: UUID, on: Bool) {
        let name = config.vpns.first { $0.id == id }?.name ?? "VPN"
        if id == VPNProfile.primary {
            setVPNWatch(on)
            return
        }
        run(on ? .vpnWatchOn : .vpnWatchOff, on ? tr("正在开启 \(name) 自动重连", "Turning on \(name) auto-reconnect") : tr("正在关闭 \(name) 自动重连", "Turning off \(name) auto-reconnect")) {
            Engine.setVPNProfileWatch(id, on: on)
        }
    }
    func connectTunnel() { run(.tunnelConnect, tr("正在连接隧道", "Connecting tunnel")) { Engine.connectTunnel(enableWatch: Prefs.tunnelAutoReconnect, takeOverWatch: false, startVPNIfNeeded: true) } }
    func disconnectTunnel() { run(.tunnelDisconnect, tr("正在断开隧道", "Disconnecting tunnel")) { Engine.disconnectTunnel() } }

    func connectJump(_ id: UUID) {
        if config.jumps.count <= 1 {
            connectTunnel()
            return
        }
        let ports = config.forwards(on: id).map(\.localPort)
        run(.tunnelConnect, tr("正在连接跳板", "Connecting jump host")) {
            for port in ports {
                Engine.connectForward(localPort: port, enableWatch: Prefs.tunnelAutoReconnect, startVPNIfNeeded: true)
            }
        }
    }

    func disconnectJump(_ id: UUID) {
        if config.jumps.count <= 1 {
            disconnectTunnel()
            return
        }
        let ports = config.forwards(on: id).map(\.localPort)
        run(.tunnelDisconnect, tr("正在断开跳板", "Disconnecting jump host")) {
            for port in ports {
                Engine.disconnectForward(localPort: port)
            }
        }
    }

    func restartJump(_ id: UUID) {
        if config.jumps.count <= 1 {
            restartTunnel()
            return
        }
        let ports = config.forwards(on: id).map(\.localPort)
        run(.tunnelRestart, tr("正在重启跳板", "Restarting jump host")) {
            for port in ports {
                Engine.disconnectForward(localPort: port)
            }
            for port in ports {
                Engine.connectForward(localPort: port, enableWatch: Prefs.tunnelAutoReconnect, startVPNIfNeeded: true)
            }
        }
    }
    func connectForward(_ port: Int) {
        let name = config.forwards.first { $0.localPort == port }?.name ?? tr("转发", "Forward")
        run(.forwardConnect(port), tr("正在连接 \(name)", "Connecting \(name)")) {
            Engine.connectForward(localPort: port, enableWatch: Prefs.tunnelAutoReconnect, startVPNIfNeeded: true)
        }
    }
    func disconnectForward(_ port: Int) {
        let name = config.forwards.first { $0.localPort == port }?.name ?? tr("转发", "Forward")
        run(.forwardDisconnect(port), tr("正在断开 \(name)", "Disconnecting \(name)")) {
            Engine.disconnectForward(localPort: port)
        }
    }
    func restartTunnel() { run(.tunnelRestart, tr("正在重启隧道", "Restarting tunnel")) { Engine.restartTunnel(enableWatch: Prefs.tunnelAutoReconnect) } }
    func takeOverVPN() { run(.vpnTakeover, tr("正在接管 VPN 守护", "Taking over the VPN watchdog")) { Engine.takeOverVPN() } }
    func takeOverTunnel() { run(.tunnelTakeover, tr("正在接管隧道守护", "Taking over the tunnel watchdog")) { Engine.takeOverTunnel() } }
    func setVPNWatch(_ on: Bool) {
        Prefs.vpnAutoReconnect = on
        run(on ? .vpnWatchOn : .vpnWatchOff, on ? tr("正在开启 VPN 自动重连", "Turning on VPN auto-reconnect") : tr("正在关闭 VPN 自动重连", "Turning off VPN auto-reconnect")) { Engine.setVPNWatch(on: on) }
    }
    func setTunnelWatch(_ on: Bool) {
        Prefs.tunnelAutoReconnect = on
        run(on ? .tunnelWatchOn : .tunnelWatchOff, on ? tr("正在开启隧道自动重连", "Turning on tunnel auto-reconnect") : tr("正在关闭隧道自动重连", "Turning off tunnel auto-reconnect")) { Engine.setTunnelWatch(on: on) }
    }

    func save(config newConfig: AppConfig) throws {
        var next = newConfig
        next.normalize()
        let problems = ConfigCheck.issues(next)
        if !problems.isEmpty {
            throw SaveError.message(problems.joined(separator: "\n"))
        }
        mergeRuntimeState(into: &next)
        try ConfigStore.save(next, overwriteCorrupt: true)
        config = next
        configWarning = nil
    }

    /// 后台操作会在磁盘上改 enabled、删转发和 VPN，内存里的 `config` 最多晚 6 秒才跟上。
    /// 界面保存时不能把这些改动写回旧值：enabled 以磁盘为准，已被后台删掉的不再复活。
    private func mergeRuntimeState(into next: inout AppConfig) {
        guard let disk = ConfigStore.loadIfValid() else { return }
        let diskForwards = Dictionary(uniqueKeysWithValues: disk.forwards.map { ($0.id, $0) })
        let knownForwards = Set(config.forwards.map(\.id))
        next.forwards = next.forwards.compactMap { forward in
            if let onDisk = diskForwards[forward.id] {
                var merged = forward
                merged.enabled = onDisk.enabled
                return merged
            }
            return knownForwards.contains(forward.id) ? nil : forward
        }
        let diskVPNs = Set(disk.vpns.map(\.id))
        let knownVPNs = Set(config.vpns.map(\.id))
        next.vpns.removeAll { knownVPNs.contains($0.id) && !diskVPNs.contains($0.id) }
    }

    func saveCredential(file: String? = nil, host: String, user: String, password: String) throws {
        try Credentials.update(file: file ?? config.credentialFile, host: host, user: user, newPassword: password)
    }

    func addVPN(name: String, host: String, user: String, password: String, vpnProtocol: String = "anyconnect", serverCert: String = "") throws {
        let id = UUID()
        let folder = ConfigStore.directory.appendingPathComponent("credentials", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(id.uuidString).path
        try Credentials.update(file: file, host: host, user: user, newPassword: password)
        var next = config
        next.vpns.append(VPNProfile(
            id: id,
            name: name,
            credentialFile: file,
            kind: "openconnect",
            serviceName: "",
            vpnProtocol: vpnProtocol,
            serverCert: serverCert
        ))
        placeNew(TopologyKey.vpn(id), near: TopologyKey.machine, in: &next, column: 1)
        try save(config: next)
    }

    func addJump(name: String, host: String, identityFile: String, vpnID: UUID = VPNProfile.primary) throws {
        let id = UUID()
        var next = config
        next.jumps.append(Jump(
            id: id,
            name: name,
            host: host,
            identityFile: identityFile,
            vpnID: vpnID == VPNProfile.primary ? nil : vpnID
        ))
        placeNew(TopologyKey.jump(id), near: TopologyKey.vpn(vpnID), in: &next, column: 2)
        try save(config: next)
    }

    func addTunnel(name: String, localPort: Int, targetHost: String, targetPort: Int, openHost: String, jumpID: UUID) throws {
        let id = UUID()
        var next = config
        next.forwards.append(Forward(
            id: id,
            name: name,
            localPort: localPort,
            targetHost: targetHost,
            targetPort: targetPort,
            openHost: openHost,
            enabled: false,
            jumpID: jumpID == Jump.primary ? nil : jumpID
        ))
        placeNew(TopologyKey.forward(id), near: TopologyKey.jump(jumpID), in: &next, column: 3)
        try save(config: next)
    }

    func updateLayout(_ key: String, origin: CGPoint) {
        var next = config
        next.setLayout(clamped(origin), for: key)
        do {
            try save(config: next)
        } catch {
            post(error.localizedDescription)
        }
    }

    func reparentForward(_ id: UUID, to jumpID: UUID) {
        var next = config
        guard let index = next.forwards.firstIndex(where: { $0.id == id }) else { return }
        let current = next.forwards[index].jumpID ?? Jump.primary
        guard current != jumpID else { return }
        next.forwards[index].jumpID = jumpID == Jump.primary ? nil : jumpID
        do {
            try save(config: next)
            post(tr("隧道已挂到新跳板，重新连接后生效", "Tunnel moved to the new jump host. Reconnect to apply"))
        } catch {
            post(error.localizedDescription)
        }
    }

    /// 设置流量先经过哪个 VPN。只改图和状态显示，不动任何连接。
    func setVPNVia(_ id: UUID, via: UUID?) {
        guard let index = config.vpns.firstIndex(where: { $0.id == id }) else { return }
        if let via {
            guard via != id, config.vpns.contains(where: { $0.id == via }) else { return }
            guard !config.upstreamIDs(of: via).contains(id) else {
                post(tr("不能绕成一圈", "That would create a loop"))
                return
            }
        }
        guard config.vpns[index].viaID != via else { return }
        var next = config
        next.vpns[index].viaID = via
        next.layout = next.defaultLayout().mapValues(LayoutPoint.init)
        do {
            try save(config: next)
            if let via, let name = next.vpns.first(where: { $0.id == via })?.name {
                post(tr("\(next.vpns[index].name) 的流量经过 \(name)", "\(next.vpns[index].name) now goes through \(name)"))
            } else {
                post(tr("\(next.vpns[index].name) 直接从本机出去", "\(next.vpns[index].name) now goes out directly from this Mac"))
            }
        } catch {
            post(error.localizedDescription)
        }
    }

    func reparentJump(_ id: UUID, to vpnID: UUID) {
        var next = config
        guard let index = next.jumps.firstIndex(where: { $0.id == id }) else { return }
        let current = next.jumps[index].vpnID ?? VPNProfile.primary
        guard current != vpnID else { return }
        next.jumps[index].vpnID = vpnID == VPNProfile.primary ? nil : vpnID
        do {
            try save(config: next)
            post(tr("跳板已挂到新 VPN", "Jump host moved to the new VPN"))
        } catch {
            post(error.localizedDescription)
        }
    }

    private func placeNew(_ key: String, near parent: String, in config: inout AppConfig, column: Int) {
        let placed = config.resolvedLayout()
        let parentOrigin = placed[parent] ?? TopologyMetrics.origin
        let step = TopologyMetrics.nodeSize.width + TopologyMetrics.columnGap
        // 上游 VPN 会让后面的列右移，新节点跟着父节点走，不按固定列号。
        let x = placed[parent] != nil
            ? parentOrigin.x + step
            : TopologyMetrics.origin.x + CGFloat(column) * step
        var y = parentOrigin.y
        let occupied = placed.values.filter { abs($0.x - x) < 40 }.map(\.y)
        while occupied.contains(where: { abs($0 - y) < TopologyMetrics.nodeSize.height }) {
            y += TopologyMetrics.nodeSize.height + TopologyMetrics.rowGap
        }
        config.setLayout(CGPoint(x: x, y: y), for: key)
    }

    private func clamped(_ point: CGPoint) -> CGPoint {
        CGPoint(x: max(8, point.x), y: max(8, point.y))
    }

    func removeForward(_ port: Int) {
        guard config.forwards.count > 1 else { return }
        let name = config.forwards.first { $0.localPort == port }?.name ?? tr("转发", "Forward")
        run(.forwardDisconnect(port), tr("正在移除 \(name)", "Removing \(name)")) {
            Engine.disconnectForward(localPort: port)
            ConfigStore.mutate { config in
                config.forwards.removeAll { $0.localPort == port }
                config.normalize()
            }
        }
    }

    func removeJump(_ id: UUID) {
        guard config.jumps.count > 1 else { return }
        if !config.forwards(on: id).isEmpty {
            post(tr("先删掉这台跳板上的隧道", "Remove the tunnels on this jump host first"))
            return
        }
        var next = config
        next.jumps.removeAll { $0.id == id }
        do {
            try save(config: next)
        } catch {
            post(error.localizedDescription)
        }
    }

    func removeVPN(_ id: UUID) {
        guard config.vpns.count > 1, let profile = config.vpns.first(where: { $0.id == id }) else { return }
        if id == VPNProfile.primary {
            post(tr("主 VPN 不能删，可以改账号", "The primary VPN can't be removed, but you can change its account"))
            return
        }
        let file = profile.credentialFile
        let snapshotConfig = config
        run(.vpnDisconnect(id), tr("正在移除 \(profile.name)", "Removing \(profile.name)")) {
            if profile.isOpenConnect {
                Engine.disconnectVPNProfile(id)
                try? FileManager.default.removeItem(atPath: Engine.vpnPidFile(for: profile, config: snapshotConfig))
                try? FileManager.default.removeItem(atPath: Engine.vpnLogFile(for: profile, config: snapshotConfig))
                try? FileManager.default.removeItem(atPath: Engine.vpnWatchdogFile(for: profile, config: snapshotConfig))
            }
            ConfigStore.mutate { config in
                config.vpns.removeAll { $0.id == id }
                config.normalize()
            }
            let path = PathExpander.expand(file)
            if !path.isEmpty, !path.hasSuffix("/.internalvpn") {
                try? FileManager.default.removeItem(atPath: path)
            }
        }
    }

    private func run(_ job: Job, _ label: String, systemVPN: Bool = false, _ work: @escaping () -> Void) {
        if systemVPN {
            guard !systemBusy else {
                post(systemBusyLabel.map { tr("\($0)，这一步还没结束", "\($0) — still in progress") } ?? tr("上一步还没结束", "The previous step is still in progress"))
                return
            }
            systemBusy = true
            systemBusyLabel = label
        } else {
            guard !busy else {
                post(busyLabel.map { tr("\($0)，这一步还没结束", "\($0) — still in progress") } ?? tr("上一步还没结束", "The previous step is still in progress"))
                return
            }
            busy = true
            busyLabel = label
        }
        self.job = job
        post(label)
        JournalStore.shared.clear()
        journal = []
        let queue = systemVPN ? Engine.systemVPNQueue : Engine.operationQueue
        queue.async {
            work()
            let lines = JournalStore.shared.snapshot()
            Task { @MainActor in
                self.journal = lines
                let result = lines.last?.trimmingCharacters(in: .whitespacesAndNewlines)
                self.post((result?.isEmpty == false ? result! : tr("完成", "Done")))
                if systemVPN {
                    self.systemBusy = false
                    self.systemBusyLabel = nil
                } else {
                    self.busy = false
                    self.busyLabel = nil
                }
                self.job = nil
                Task { await self.refresh() }
            }
        }
    }

    private func post(_ text: String) {
        statusLine = String(text.prefix(180))
        statusNonce += 1
    }

    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private func refreshLoop() async {
        while !Task.isCancelled {
            if !busy {
                await refresh()
            }
            try? await Task.sleep(for: .seconds(6))
        }
    }
}

// MARK: - 给界面用的状态

extension AppModel {
    func isOn(_ profile: VPNProfile) -> Bool {
        if profile.isSystemVPN { return vpn.systemUp.contains(profile.serviceName) }
        if vpn.activeOpenConnect[profile.id] != nil { return true }
        if profile.id == VPNProfile.primary { return vpn.processAlive && vpn.phase == .up }
        return false
    }

    func isOn(_ jump: Jump) -> Bool {
        if tunnel.runningJumpHosts.contains(jump.host) { return true }
        return config.jumps.count == 1 && tunnel.autosshRunning
    }

    func status(of forward: Forward) -> PortStatus {
        if let found = tunnel.ports.first(where: { $0.localPort == forward.localPort }) {
            return found
        }
        return PortStatus(
            name: forward.name,
            localPort: forward.localPort,
            target: forward.target,
            browseLabel: forward.browseLabel,
            browseURL: forward.browseURL?.absoluteString ?? "",
            enabled: forward.enabled,
            listening: false,
            httpOK: false
        )
    }

    /// 转发是否算「开着」：通了，或者端口已经在听（远端暂时没响应）。
    func isOn(_ forward: Forward) -> Bool {
        let port = status(of: forward)
        return port.httpOK || port.listening
    }

    func vpnHost(_ profile: VPNProfile) -> String {
        Credentials.load(file: profile.credentialFile)?.host ?? ""
    }

    /// VPN 和隧道的自动重连都开着。
    var autoReconnectOn: Bool { vpn.watch != .off && tunnel.watch != .off }

    func setAutoReconnect(_ on: Bool) {
        Prefs.vpnAutoReconnect = on
        Prefs.tunnelAutoReconnect = on
        run(on ? .vpnWatchOn : .vpnWatchOff, on ? tr("正在开启自动重连", "Turning on auto-reconnect") : tr("正在关闭自动重连", "Turning off auto-reconnect")) {
            Engine.setVPNWatch(on: on)
            Engine.setTunnelWatch(on: on)
        }
    }

    func disconnectAll() {
        run(.tunnelDisconnect, tr("正在全部断开", "Disconnecting everything")) {
            Engine.disconnectAll()
        }
    }

    func updateForward(_ id: UUID, name: String, localPort: Int, targetHost: String, targetPort: Int, openHost: String) throws {
        var next = config
        guard let index = next.forwards.firstIndex(where: { $0.id == id }) else { return }
        next.forwards[index].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        next.forwards[index].localPort = localPort
        next.forwards[index].targetHost = targetHost.trimmingCharacters(in: .whitespacesAndNewlines)
        next.forwards[index].targetPort = targetPort
        next.forwards[index].openHost = openHost.trimmingCharacters(in: .whitespacesAndNewlines)
        try save(config: next)
    }

    func updateHealthCheck(_ draft: AppConfig) throws {
        var next = config
        next.routeMarker = draft.routeMarker
        next.pingHost = draft.pingHost
        next.vpnWatchdogInterval = draft.vpnWatchdogInterval
        next.vpnFailThreshold = draft.vpnFailThreshold
        next.tunnelWatchdogInterval = draft.tunnelWatchdogInterval
        next.tunnelFailThreshold = draft.tunnelFailThreshold
        next.reconnectTimeout = draft.reconnectTimeout
        next.openconnectPath = draft.openconnectPath
        next.autosshPath = draft.autosshPath
        try save(config: next)
    }
}

enum Job: Equatable {
    case vpnConnect(UUID), vpnDisconnect(UUID), vpnRestart(UUID)
    case vpnOpenApp, vpnQuitApp
    case tunnelConnect, tunnelDisconnect, tunnelRestart
    case forwardConnect(Int), forwardDisconnect(Int)
    case vpnTakeover, tunnelTakeover
    case vpnWatchOn, vpnWatchOff
    case tunnelWatchOn, tunnelWatchOff
    case setup
}

struct Banner: Equatable {
    var text: String
    var action: SetupAction?
}

enum SetupAction: Equatable {
    case installDependencies
    case configureSudo
    case openHomebrew

    var title: String {
        switch self {
        case .installDependencies: return tr("用 Homebrew 安装", "Install with Homebrew")
        case .configureSudo: return tr("配置免密 sudo", "Set up sudo")
        case .openHomebrew: return tr("打开 brew.sh", "Open brew.sh")
        }
    }
}

enum AppLocator {
    nonisolated(unsafe) static weak var model: AppModel?
}

enum SaveError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}

extension WatchdogOwner {
    var label: String {
        switch self {
        case .off: return tr("自动重连：关", "Auto-reconnect: off")
        case .shell: return tr("自动重连：终端守护", "Auto-reconnect: terminal watchdog")
        case .app: return tr("自动重连：本应用", "Auto-reconnect: this app")
        case .both: return tr("自动重连：终端和本应用都在跑", "Auto-reconnect: both terminal and this app are running")
        case .stale: return tr("自动重连：标记还在，进程不在", "Auto-reconnect: flag set, process not running")
        }
    }
}

extension LinkPhase {
    var title: String {
        switch self {
        case .checking: return tr("检查中", "Checking")
        case .up: return tr("已连接", "Connected")
        case .degraded: return tr("不完整", "Incomplete")
        case .down: return tr("未连接", "Disconnected")
        }
    }
}
