import Darwin
import Foundation

enum SelfTest {
    static func run() -> Int32 {
        var failed = 0
        func check(_ name: String, _ condition: Bool) {
            if condition {
                print("ok  \(name)")
            } else {
                print("FAIL \(name)")
                failed += 1
            }
        }

        check("appearance default", AppearanceChoice.parse(nil) == .system)
        check("appearance dark", AppearanceChoice.parse("dark") == .dark)
        check("appearance unknown", AppearanceChoice.parse("nope") == .system)
        check("language default", AppLanguage.parse(nil) == .system && AppLanguage.parse("nope") == .system)
        check("language follows chinese system", L10n.isChinese(.system, preferred: ["zh-Hans-CN", "en-CN"]))
        check("language follows traditional chinese", L10n.isChinese(.system, preferred: ["zh-Hant-TW"]))
        check("language falls back to english", !L10n.isChinese(.system, preferred: ["ja-JP", "zh-Hans"]))
        check("language empty list is english", !L10n.isChinese(.system, preferred: []))
        check("language forced", L10n.isChinese(.zh, preferred: ["en-US"]) && !L10n.isChinese(.en, preferred: ["zh-Hans"]))
        check("default name to english", L10n.localizedDefault("跳板", chinese: false) == "Jump host")
        check("default name to chinese", L10n.localizedDefault("Local", chinese: true) == "本机")
        check("custom name untouched", L10n.localizedDefault("GitLab", chinese: false) == "GitLab" && L10n.localizedDefault("跳板 2", chinese: false) == "跳板 2")

        let parsed = Credentials.parse("host=vpn.example\nuser=alice\npassword=s3cret\n")
        check("parse credential", parsed?.host == "vpn.example" && parsed?.user == "alice" && parsed?.password == "s3cret")
        check("reject incomplete", Credentials.parse("host=vpn.example\nuser=alice\n") == nil)
        check("keep password spaces", Credentials.parse("host=h\nuser=u\npassword=a b\n")?.password == "a b")

        let redacted = Redact.line("password=s3cret")
        check("redact password", redacted == "password=***" && !redacted.contains("s3cret"))

        let procs = Shell.parsePS("  42 zsh -c source ~/.zshrc; _vpn_watchdog\n  7 /Applications/NetLink.app/Contents/MacOS/NetLink --service\n")
        check("parse ps", procs.count == 2 && procs[0].pid == 42 && procs[0].command.contains("_vpn_watchdog"))
        check(
            "real zsh watchdog",
            Engine.isShellWatchdog("zsh -c source ~/.zshrc >/dev/null 2>&1; _vpn_watchdog", marker: "_vpn_watchdog")
        )
        check(
            "search command is not a watchdog",
            !Engine.isShellWatchdog("/bin/zsh -c ps | awk '/_vpn_watchdog/'", marker: "_vpn_watchdog")
        )
        check("parse service", procs[1].command.contains("--service"))

        let sample = [
            Forward(name: "Web", localPort: 80, targetHost: "10.0.0.10", targetPort: 80, openHost: "web.example.internal"),
            Forward(name: "Admin", localPort: 8080, targetHost: "10.0.0.11", targetPort: 80),
        ]
        let config: AppConfig = {
            var made = AppConfig()
            made.forwards = sample
            return made
        }()
        let args = Engine.openConnectArguments(host: "https://vpn.example", user: "alice", pidFile: "/tmp/p", timeout: 30)
        check("openconnect uses stdin password", args.contains("--passwd-on-stdin") && args.contains("--background") && args.contains("--non-inter"))
        check("password stays out of argv", !args.joined(separator: " ").contains("s3cret"))
        let scoped = """
        DNS configuration (for scoped queries)
        resolver #1
          nameserver[0] : 192.0.2.1
          if_index : 7 (en7)
        resolver #2
          nameserver[0] : 198.18.0.2
          if_index : 8 (utun2)
        """
        check("static network DNS stays scoped", VPNEndpoint.scopedDNS(scoped, device: "en7") == ["192.0.2.1"])
        let endpoint = "https://vpn.example:8443/team"
        var calls: [String] = []
        var systemIP = "198.19.255.254"
        var answer = "203.0.113.9"
        let lookup: VPNEndpoint.Query = { path, input in
            calls.append(input.joined(separator: " "))
            switch path {
            case "/usr/bin/dscacheutil": return "ip_address: \(systemIP)"
            case "/usr/sbin/scutil": return "Network interfaces: utun5 en7"
            case "/usr/sbin/ipconfig": return input.last == "router" ? "192.0.2.1" : "198.18.0.2 192.0.2.2"
            case "/usr/bin/dig": return input.first == "@192.0.2.1" ? "alias.example.\n\(answer)\n" : "198.18.0.4"
            case "/sbin/route": return "destination: 203.0.113.9\ngateway: 192.0.2.254\ninterface: en7"
            default: return ""
            }
        }
        var diagnostics: [String] = []
        func resolveTest(_ host: String) -> VPNEndpoint.Decision {
            VPNEndpoint.resolve(host, run: lookup) { diagnostics.append($0) }
        }
        check("literal addresses skip DNS", resolveTest("203.0.113.10:433") == .system &&
              resolveTest("https://[2001:db8::1]/vpn") == .system && calls.isEmpty)
        check("fake DNS fallback", resolveTest(endpoint) == .override("vpn.example:203.0.113.9"))
        check("physical network only", calls.contains("getoption en7 router") &&
              !calls.contains { $0.contains("utun") || $0.hasPrefix("@198.18.") })
        check("gateway mismatch logged", diagnostics.last?.contains("192.0.2.254") == true)
        answer = "203.0.113.11"
        check("resolve again on reconnect", resolveTest("vpn.example") == .override("vpn.example:203.0.113.11"))
        answer = "198.18.0.1"
        check("never forward synthetic answer", resolveTest(endpoint) == .unavailable)
        calls.removeAll()
        systemIP = "198.20.0.1"
        check("ordinary DNS unchanged", resolveTest(endpoint) == .system && calls.count == 1)
        let mapped = Engine.openConnectArguments(host: endpoint, user: "alice", pidFile: "/tmp/p", timeout: 30,
                                                 resolve: "vpn.example:203.0.113.9")
        check("preserve TLS hostname, port and path", mapped.contains(endpoint) &&
              mapped.contains("--resolve=vpn.example:203.0.113.9") &&
              Engine.hostInOpenConnect("openconnect " + mapped.joined(separator: " ")) == "vpn.example:8443")
        let fortiOCArgs = Engine.openConnectArguments(
            host: "https://203.0.113.10:433",
            user: "alice",
            pidFile: "/tmp/f.pid",
            timeout: 30,
            vpnProtocol: "fortinet",
            serverCert: "pin-sha256:AAAA="
        )
        check("fortinet openconnect args", fortiOCArgs.contains("--protocol=fortinet") && fortiOCArgs.contains("--servercert=pin-sha256:AAAA=") && fortiOCArgs.contains("--passwd-on-stdin"))
        check("fortinet password stays out of argv", !fortiOCArgs.joined(separator: " ").contains("s3cret"))
        let forwardArgs = Engine.autosshArguments(config: config)
        check("autossh forwards", forwardArgs.contains("80:10.0.0.10:80") && forwardArgs.contains("8080:10.0.0.11:80"))
        let oneForward = Engine.autosshArguments(config: config, forwards: [sample[0]])
        check("single forward args", oneForward.contains("80:10.0.0.10:80") && !oneForward.contains("8080:10.0.0.11:80"))
        check("autossh jump", forwardArgs.last == "user@jump.example.com")
        var extra = config
        let other = Jump(name: "备用", host: "bob@10.1.1.1", identityFile: "~/.ssh/bob")
        extra.jumps.append(other)
        let extraForward = Forward(name: "临时", localPort: 9000, targetHost: "10.1.1.2", targetPort: 80, enabled: false, jumpID: other.id)
        let extraArgs = Engine.autosshArguments(config: extra, forwards: [extraForward])
        check("extra jump host", extraArgs.last == "bob@10.1.1.1")
        check("extra jump key", extraArgs.contains(PathExpander.expand("~/.ssh/bob")))
        check("primary args ignore extra jump", forwardArgs.last == "user@jump.example.com" && !forwardArgs.contains("bob@10.1.1.1"))
        let legacy = try? JSONDecoder().decode(AppConfig.self, from: Data(#"{"jumpHost":"a@b","identityFile":"~/.ssh/a","credentialFile":"~/.internalvpn"}"#.utf8))
        check("legacy config grows a jump and vpn", legacy?.jumps.first?.id == Jump.primary && legacy?.vpns.first?.id == VPNProfile.primary && legacy?.jumpHost == "a@b" && legacy?.vpns.first?.kind == "openconnect")
        check("legacy layout version", legacy?.layoutVersion == 0)
        let fresh = config.defaultLayout()
        let machine = fresh[TopologyKey.machine]!
        let vpn = fresh[TopologyKey.vpn(VPNProfile.primary)]!
        let jump = fresh[TopologyKey.jump(Jump.primary)]!
        let git = fresh[TopologyKey.forward(sample[0].id)]!
        let server = fresh[TopologyKey.forward(sample[1].id)]!
        check("default reads left to right", machine.x < vpn.x && vpn.x < jump.x && jump.x < git.x && git.x == server.x)
        check("default centers the chain", abs(machine.y - vpn.y) < 0.5 && abs(vpn.y - jump.y) < 0.5 && git.y < jump.y && jump.y < server.y)
        var saved = AppConfig()
        saved.setLayout(CGPoint(x: 9, y: 8), for: TopologyKey.machine)
        let kept = saved.resolvedLayout()[TopologyKey.machine]!
        check("saved position wins", kept.x == 9 && kept.y == 8)
        var graph = AppConfig()
        graph.vpns.append(VPNProfile(id: VPNProfile.shadowrocket, name: "Shadowrocket", credentialFile: "", kind: "shadowrocket", serviceName: "Shadowrocket"))
        graph.vpns.append(VPNProfile(id: VPNProfile.forticlient, name: "FortiClient", credentialFile: "", kind: "forticlient", serviceName: "VPN"))
        let arranged = graph.defaultLayout()
        let companyY = arranged[TopologyKey.vpn(VPNProfile.primary)]!.y
        let shadowY = arranged[TopologyKey.vpn(VPNProfile.shadowrocket)]!.y
        let fortiY = arranged[TopologyKey.vpn(VPNProfile.forticlient)]!.y
        check("default puts the tunnel vpn in the middle", shadowY < companyY && companyY < fortiY)
        check("db forward uses cylinder", NodeLook.serviceSymbol(name: "dev-db", targetPort: 3306) == "cylinder.split.1x2")
        check("gateway forward uses network", NodeLook.serviceSymbol(name: "dev-gateway", targetPort: 443) == "network")
        let bulky = (0..<400).map { "\($0 + 1) /usr/bin/x " + String(repeating: "a", count: 1000) }.joined(separator: "\n") + "\n99999 /app/NetLink --service\n"
        check("late pids survive parsing", Shell.parsePS(bulky).last?.pid == 99999)
        let bigRun = Shell.run("/bin/sh", ["-c", "head -c 300000 /dev/zero | tr '\\0' a"], maxOutput: 400_000)
        check("run honours output cap", bigRun.stdout.count == 300_000)
        check("tcp health target", Engine.tcpTarget("10.0.0.1:22")?.port == 22 && Engine.tcpTarget("10.0.0.1") == nil && Engine.tcpTarget("host:99999") == nil)
        var chained = config
        chained.vpns.append(VPNProfile(id: VPNProfile.shadowrocket, name: "Shadowrocket", credentialFile: "", kind: "shadowrocket", serviceName: "Shadowrocket"))
        chained.vpns[0].viaID = VPNProfile.shadowrocket
        let hop = chained.defaultLayout()
        let hopMachine = hop[TopologyKey.machine]!
        let hopProxy = hop[TopologyKey.vpn(VPNProfile.shadowrocket)]!
        let hopVPN = hop[TopologyKey.vpn(VPNProfile.primary)]!
        let hopJump = hop[TopologyKey.jump(Jump.primary)]!
        let hopForward = hop[TopologyKey.forward(sample[0].id)]!
        check("via puts the upstream between machine and vpn", hopMachine.x < hopProxy.x && hopProxy.x < hopVPN.x && hopVPN.x < hopJump.x && hopJump.x < hopForward.x)
        check("via chain stays on one row", abs(hopProxy.y - hopVPN.y) < 0.5 && abs(hopMachine.y - hopProxy.y) < 0.5)
        var looped = chained
        looped.vpns[1].viaID = VPNProfile.primary
        looped.normalize()
        check("via loop is broken", looped.vpns.contains { $0.viaID == nil })
        var dangling = AppConfig()
        dangling.vpns[0].viaID = UUID()
        dangling.normalize()
        check("dangling via is cleared", dangling.vpns[0].viaID == nil)
        check("via upstream lookup", chained.upstreamIDs(of: VPNProfile.primary) == [VPNProfile.shadowrocket] && chained.upstreamIDs(of: VPNProfile.shadowrocket).isEmpty)
        check("via encodes and decodes", (try? JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(chained)))?.vpns.first?.viaID == VPNProfile.shadowrocket)
        let oldVPN = try? JSONDecoder().decode(VPNProfile.self, from: Data(#"{"id":"B1000000-0000-4000-8000-000000000001","name":"VPN","credentialFile":"~/.internalvpn"}"#.utf8))
        check("old vpn profile stays openconnect", oldVPN?.kind == "openconnect" && oldVPN?.isShadowrocket == false && oldVPN?.effectiveProtocol == "anyconnect" && oldVPN?.serverCert == "")
        let fortiVPN = VPNProfile(id: VPNProfile.forticlient, name: "DK", credentialFile: "~/.dk", kind: "openconnect", serviceName: "", vpnProtocol: "fortinet", serverCert: "pin-sha256:abc=")
        let fortiRoundTrip = (try? JSONEncoder().encode(fortiVPN)).flatMap { try? JSONDecoder().decode(VPNProfile.self, from: $0) }
        check("fortinet vpn profile roundtrip", fortiRoundTrip?.isFortinet == true && fortiRoundTrip?.serverCert == "pin-sha256:abc=")

        let encoded = try? JSONEncoder().encode(config)
        let decoded = encoded.flatMap { try? JSONDecoder().decode(AppConfig.self, from: $0) }
        check("config roundtrip", decoded?.forwards.count == 2 && decoded?.jumpHost == config.jumpHost)
        let gitlabHTML = #"<link rel="apple-touch-icon" href="/apple.png" /><link rel="icon" type="image/png" href="/assets/favicon.png" />"#
        let gitlabIcon = SiteIconLookup.linkIcon(in: gitlabHTML, base: URL(string: "http://web.example.internal/users/sign_in")!)
        check("gitlab tab icon", gitlabIcon?.absoluteString == "http://web.example.internal/assets/favicon.png")
        let jumpHTML = "<html><head><title></title></head></html>"
        check("page without icon link", SiteIconLookup.linkIcon(in: jumpHTML, base: URL(string: "http://127.0.0.1:8080/")!) == nil)
        let jumpJSON = Data(#"{"INTERFACE":{"favicon":"/static/img/facio.ico","login_title":"JumpServer"}}"#.utf8)
        let jumpIcon = SiteIconLookup.interfaceFavicon(in: jumpJSON, base: URL(string: "http://127.0.0.1:8080")!)
        check("jumpserver tab icon", jumpIcon?.absoluteString == "http://127.0.0.1:8080/static/img/facio.ico")
        check("png is an image", SiteIconLookup.isImage(Data([0x89, 0x50, 0x4E, 0x47, 0x0D]), type: "image/png"))
        check("html is not an image", !SiteIconLookup.isImage(Data("<html>".utf8), type: "text/html"))

        check("named forward opens by name", sample[0].browseURL?.absoluteString == "http://web.example.internal/")
        check("plain forward opens locally", sample[1].browseURL?.absoluteString == "http://127.0.0.1:8080/")
        let legacyForward = try? JSONDecoder().decode(
            Forward.self,
            from: Data(#"{"name":"Web","localPort":80,"targetHost":"10.0.0.10","targetPort":80}"#.utf8)
        )
        check("forward without open host opens locally", legacyForward?.browseURL?.absoluteString == "http://127.0.0.1/")
        check("forward check defaults to http", legacyForward?.check == .http)


        // 进程识别：只认程序本身，不认参数里碰巧出现的字符串
        check("openconnect by executable", Engine.isOpenConnect("/opt/homebrew/bin/openconnect --protocol=anyconnect vpn.example --background"))
        check("openconnect fortinet recognized", Engine.isOpenConnect("/opt/homebrew/bin/openconnect --protocol=fortinet https://203.0.113.10:433 --background"))
        check("editor on a file is not openconnect", !Engine.isOpenConnect("vim /tmp/openconnect-anyconnect.conf"))
        let ourLog = PathExpander.expand(config.tunnelLogFile)
        let ours = Proc(pid: 5, command: "/opt/homebrew/bin/autossh -M 0 -f -N -E \(ourLog) -i /k -L 80:10.0.0.10:80 user@jump.example.com")
        let childSSH = Proc(pid: 6, command: "/usr/bin/ssh -N -E \(ourLog) -i /k -L 80:10.0.0.10:80 user@jump.example.com")
        let manual = Proc(pid: 7, command: "/usr/bin/ssh -L 80:10.0.0.10:80 user@jump.example.com")
        let unrelated = Proc(pid: 8, command: "/usr/bin/vim notes-about-autossh.txt -E \(ourLog)")
        // 真实的 autossh -f 父进程：-f 被抹成空格，命令行里没有 -L 参数。
        let realParent = Proc(pid: 5, command: "/opt/homebrew/bin/autossh -M 0    -N -E \(ourLog) -i /k -o ServerAliveInterval=30 -L", ppid: 1)
        let realChild = Proc(pid: 6, command: "/usr/bin/ssh -N -E \(ourLog) -i /k -L 80:10.0.0.10:80 user@jump.example.com", ppid: 5)
        let otherParent = Proc(pid: 9, command: "/opt/homebrew/bin/autossh -M 0    -N -E \(ourLog) -i /k -L", ppid: 1)
        let otherChild = Proc(pid: 10, command: "/usr/bin/ssh -N -E \(ourLog) -i /k -L 3306:10.0.0.11:3306 user@jump.example.com", ppid: 9)
        let found = Engine.carriers(spec: "80:10.0.0.10:80", config: config, procs: [realParent, realChild, otherParent, otherChild]).map(\.pid).sorted()
        check("carriers include autossh parent without -L", found == [5, 6])
        check("our autossh is recognised", Engine.isOurAutossh(ours, config: config))
        check("our ssh child is recognised", Engine.isOurForwardingSSH(childSSH, config: config))
        check("manual ssh -L is left alone", !Engine.isOurForwardingSSH(manual, config: config) && !Engine.isOurAutossh(manual, config: config))
        check("unrelated command is left alone", !Engine.isOurAutossh(unrelated, config: config) && !Engine.isOurForwardingSSH(unrelated, config: config))

        // 自动写入的 sudoers 规则
        let commands = Setup.sudoCommands(config: AppConfig())
        let rule = Setup.sudoersRule(user: "alice", commands: commands) ?? ""
        check("sudoers rule", rule.contains("alice ALL=(root) NOPASSWD: /opt/homebrew/bin/openconnect, /opt/homebrew/bin/autossh, /bin/kill, /usr/sbin/lsof, /usr/bin/true\n"))
        check("sudoers user injection refused", Setup.sudoersRule(user: "alice ALL=(ALL) NOPASSWD: ALL #", commands: commands) == nil)
        check("sudoers user newline refused", Setup.sudoersRule(user: "alice\nroot", commands: commands) == nil)
        check("sudoers path comma refused", Setup.sudoersRule(user: "alice", commands: ["/bin/kill, ALL"]) == nil)
        check("sudoers path relative refused", Setup.sudoersRule(user: "alice", commands: ["kill"]) == nil)
        check("sudoers path dotdot refused", Setup.sudoersRule(user: "alice", commands: ["/opt/../bin/sh"]) == nil)
        let script = Setup.installScript(rule: rule)
        check("sudoers script validates first", script.contains("visudo -cqf") && script.contains("install -m 0440 -o root -g wheel"))
        check("sudoers script carries rule as base64", !script.contains("NOPASSWD") && script.contains(Data(rule.utf8).base64EncodedString()))
        check("applescript escaping", Setup.appleScriptString(#"a "b" \c"#) == #""a \"b\" \\c""#)
        var custom = AppConfig()
        custom.openconnectPath = "/nonexistent/openconnect"
        custom.autosshPath = "/nonexistent/autossh"
        check("custom path is not a brew formula", Setup.missingFormulas(config: custom, brew: "/opt/homebrew/bin/brew").isEmpty)
        var brewed = AppConfig()
        brewed.openconnectPath = "/nonexistent-brew/bin/openconnect"
        brewed.autosshPath = "/nonexistent-brew/bin/autossh"
        check("missing brew formulas", Setup.missingFormulas(config: brewed, brew: "/nonexistent-brew/bin/brew") == ["openconnect", "autossh"])

        // sudo 只碰家目录下的 .pid / .log
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        check("sudo path: pid file allowed", SudoPath.allowed(home + "/.openconnect.pid"))
        check("sudo path: outside home refused", !SudoPath.allowed("/etc/sudoers"))
        check("sudo path: wrong suffix refused", !SudoPath.allowed(home + "/.ssh/id_ed25519"))
        check("sudo path: dotdot refused", !SudoPath.allowed(home + "/../../etc/passwd.log"))
        var evil = config
        evil.vpnLogFile = "/etc/sudoers.log"
        check("config check rejects log outside home", !ConfigCheck.issues(evil).isEmpty)
        evil = config
        evil.jumps[0].host = "-oProxyCommand=sh@x"
        check("config check rejects option-like jump host", !ConfigCheck.issues(evil).isEmpty)
        evil = config
        evil.vpns[0].vpnProtocol = "bogus"
        check("config check rejects invalid vpn protocol", !ConfigCheck.issues(evil).isEmpty)
        evil = config
        evil.vpns[0].serverCert = "--bad cert"
        check("config check rejects malformed server cert", !ConfigCheck.issues(evil).isEmpty)
        check("default config passes its own checks", ConfigCheck.issues(AppConfig()).isEmpty)

        // 凭据文件：一开始就是 0600，换行会被拒绝
        let credPath = NSTemporaryDirectory() + "netlink-selftest-\(getpid()).cred"
        defer { try? FileManager.default.removeItem(atPath: credPath) }
        do {
            try Credentials.update(file: credPath, host: "h", user: "u", newPassword: "p w")
            let mode = (try? FileManager.default.attributesOfItem(atPath: credPath)[.posixPermissions] as? Int) ?? 0
            check("credential file is 0600", mode == 0o600)
            check("credential round trip", Credentials.load(file: credPath)?.password == "p w")
        } catch {
            check("credential write", false)
        }
        check("credential newline rejected", (try? Credentials.update(file: credPath, host: "h", user: "u", newPassword: "a\nb")) == nil)
        check("credential key spaces tolerated", Credentials.parse("host = h\nuser = u\npassword=p\n")?.host == "h")

        // 同进程里不同线程也要互斥
        var inside = 0
        var overlapped = false
        let overlapLock = NSLock()
        let group = DispatchGroup()
        for _ in 0..<4 {
            group.enter()
            DispatchQueue.global().async {
                FileLock.with {
                    overlapLock.lock()
                    inside += 1
                    if inside > 1 { overlapped = true }
                    overlapLock.unlock()
                    Thread.sleep(forTimeInterval: 0.05)
                    overlapLock.lock()
                    inside -= 1
                    overlapLock.unlock()
                }
                group.leave()
            }
        }
        group.wait()
        check("file lock excludes threads", !overlapped)

        // 配置导入导出
        var transferConfig = config
        transferConfig.vpns.append(VPNProfile(id: VPNProfile.forticlient, name: "DK", credentialFile: "~/.dk", kind: "openconnect", vpnProtocol: "fortinet", serverCert: "pin-sha256:xyz="))
        if let exported = try? ConfigTransfer.export(transferConfig),
           let back = try? ConfigTransfer.parse(exported) {
            check("export then import round trips", back.config == transferConfig && back.issues.isEmpty)
            check("export preserves fortinet fields", back.config.vpns.last?.isFortinet == true && back.config.vpns.last?.serverCert == "pin-sha256:xyz=")
            check("export has no password", !(String(data: exported, encoding: .utf8) ?? "").contains("password"))
        } else {
            check("export then import round trips", false)
        }
        check("empty json is not a config", (try? ConfigTransfer.parse(Data("{}".utf8))) == nil)
        check("unrelated json is not a config", (try? ConfigTransfer.parse(Data(#"{"name":"x"}"#.utf8))) == nil)
        check("array is not a config", (try? ConfigTransfer.parse(Data("[1,2]".utf8))) == nil)
        check("garbage is not a config", (try? ConfigTransfer.parse(Data("nope".utf8))) == nil)
        let risky = Data(#"{"jumps":[{"name":"x","host":"a@b","identityFile":"~/k"}],"forwards":[{"name":"w","localPort":80,"targetHost":"10.0.0.1","targetPort":80}],"vpnLogFile":"/etc/evil.log"}"#.utf8)
        check("import reports bad paths", ((try? ConfigTransfer.parse(risky))?.issues.isEmpty) == false)
        let needsLogin = Data(#"{"jumps":[{"name":"x","host":"a@b","identityFile":"~/k"}],"forwards":[{"name":"w","localPort":80,"targetHost":"10.0.0.1","targetPort":80}],"vpns":[{"name":"远端 VPN","credentialFile":"~/netlink-does-not-exist.cred"}]}"#.utf8)
        check("import lists missing credentials", (try? ConfigTransfer.parse(needsLogin))?.missingCredentials == ["远端 VPN"])

        // 带机密的导出：内容直接进文件，导入后落到应用自己的目录
        do {
            let scratch = NSTemporaryDirectory() + "netlink-transfer-\(getpid())"
            try? FileManager.default.createDirectory(atPath: scratch, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(atPath: scratch) }
            let credFile = scratch + "/vpn.cred"
            let keyFile = scratch + "/id_test"
            try Credentials.update(file: credFile, host: "vpn.example", user: "alice", newPassword: "s3cret pw")
            let keyText = "-----BEGIN OPENSSH PRIVATE KEY-----\nAAAA\n-----END OPENSSH PRIVATE KEY-----\n"
            try keyText.write(toFile: keyFile, atomically: true, encoding: .utf8)

            var source = config
            source.vpns[0].credentialFile = credFile
            source.jumps[0].identityFile = keyFile
            source.normalize()
            let full = try ConfigTransfer.export(source, includeSecrets: true)
            let fullText = String(data: full, encoding: .utf8) ?? ""
            check("export embeds the account", fullText.contains("s3cret pw") && fullText.contains("alice"))
            check("export embeds the private key", fullText.contains("BEGIN OPENSSH PRIVATE KEY"))
            check("export drops local file paths", !fullText.contains(credFile) && !fullText.contains(keyFile))

            let plain = String(data: try ConfigTransfer.export(source, includeSecrets: false), encoding: .utf8) ?? ""
            check("plain export has no secrets", !plain.contains("s3cret pw") && !plain.contains("PRIVATE KEY"))

            let preview = try ConfigTransfer.parse(full)
            check("import sees the secrets", preview.secrets.credentials.count == 1 && preview.secrets.keys.count == 1)
            check("import with secrets has no issues", preview.issues.isEmpty && preview.missingCredentials.isEmpty)

            let target = URL(fileURLWithPath: scratch + "/target")
            let ready = try ConfigTransfer.materialize(preview, into: target)
            let credPath = ready.vpns[0].credentialFile
            let keyPath = ready.jumps[0].identityFile
            check("materialized under app dir", credPath.hasPrefix(target.path) && keyPath.hasPrefix(target.path))
            check("materialized account works", Credentials.load(file: credPath)?.password == "s3cret pw")
            let keyMode = (try? FileManager.default.attributesOfItem(atPath: keyPath)[.posixPermissions] as? Int) ?? 0
            check("materialized key is 0600", keyMode == 0o600)
            check("materialized config passes checks", ConfigCheck.issues(ready).isEmpty)
            check("primary mirrors follow", ready.credentialFile == credPath && ready.identityFile == keyPath)

            // 文件里写的路径不会被当成写入目标
            var tricky = try JSONSerialization.jsonObject(with: full) as! [String: Any]
            var jumps = tricky["jumps"] as! [[String: Any]]
            jumps[0]["identityFile"] = scratch + "/should-not-exist"
            tricky["jumps"] = jumps
            let trickyPreview = try ConfigTransfer.parse(JSONSerialization.data(withJSONObject: tricky))
            _ = try ConfigTransfer.materialize(trickyPreview, into: target)
            check("embedded path is not a write target", !FileManager.default.fileExists(atPath: scratch + "/should-not-exist"))

            var notKey = try JSONSerialization.jsonObject(with: full) as! [String: Any]
            var badJumps = notKey["jumps"] as! [[String: Any]]
            badJumps[0]["identity"] = "echo pwned >> ~/.zshrc"
            notKey["jumps"] = badJumps
            check("non-key identity is rejected", try ConfigTransfer.parse(JSONSerialization.data(withJSONObject: notKey)).issues.isEmpty == false)
        } catch {
            check("secret transfer ran (\(error))", false)
        }
        check("portable path under home", ConfigTransfer.portable("/Users/x/keys/a", home: "/Users/x") == "~/keys/a")
        check("portable path elsewhere is kept", ConfigTransfer.portable("/etc/a", home: "/Users/x") == "/etc/a")

        var broken = config
        broken.forwards.append(Forward(name: "重复", localPort: 80, targetHost: "10.0.0.1", targetPort: 80))
        check("duplicate port rejected", !ConfigCheck.issues(broken).isEmpty)

        check("shell owns watch", Engine.classifyWatch(flag: true, shell: true, serviceAlive: false) == .shell)
        check("app owns watch", Engine.classifyWatch(flag: true, shell: false, serviceAlive: true) == .app)
        check("both owners", Engine.classifyWatch(flag: true, shell: true, serviceAlive: true) == .both)
        check("stale flag", Engine.classifyWatch(flag: true, shell: false, serviceAlive: false) == .stale)
        check("watch off", Engine.classifyWatch(flag: false, shell: false, serviceAlive: true) == .off)
        check("no restart while shell owns it", !Engine.shouldRestart(flag: true, shell: true, healthy: false, fails: 9, threshold: 2))
        check("no restart when healthy", !Engine.shouldRestart(flag: true, shell: false, healthy: true, fails: 9, threshold: 2))
        check("backoff doubles from 30s", Engine.restartDelay(afterAttempts: 1) == 30 && Engine.restartDelay(afterAttempts: 2) == 60 && Engine.restartDelay(afterAttempts: 4) == 240)
        check("backoff is capped", Engine.restartDelay(afterAttempts: 50) == 1800)
        check("no backoff before the first restart", Engine.restartDelay(afterAttempts: 0) == 0)
        check("restart at threshold", Engine.shouldRestart(flag: true, shell: false, healthy: false, fails: 2, threshold: 2))
        check("wait for second failure", !Engine.shouldRestart(flag: true, shell: false, healthy: false, fails: 1, threshold: 2))

        FileLock.with {}
        check("file lock", true)
        // 父进程关掉写端后，短命令的管道读端必须能结束，否则守护进程会把 FD 泄漏光。
        let pipeProbe = Shell.run("/bin/echo", ["pipe-ok"], timeout: 5)
        check("shell closes pipe ends", pipeProbe.ok && pipeProbe.stdout.contains("pipe-ok"))
        let stdinProbe = Shell.run("/usr/bin/tr", ["a-z", "A-Z"], stdin: Data("forti-in".utf8), timeout: 5)
        check("shell stdin reaches child", stdinProbe.ok && stdinProbe.stdout.contains("FORTI-IN"))
        check("vpn host key strips url", Engine.vpnHostKey("https://vpn.techtanium.com") == "vpn.techtanium.com")
        check("vpn host key keeps host", Engine.vpnHostKey("vpn.techtanium.com") == "vpn.techtanium.com")
        check("vpn host key preserves port", Engine.vpnHostKey("https://203.0.113.10:433/remote/login") == "203.0.113.10:433")
        check("forticlient parse host port url", FortiClient.parseHostPort("https://203.0.113.10:433/x")?.port == 433 && FortiClient.parseHostPort("https://203.0.113.10:433/x")?.host == "203.0.113.10")
        check("forticlient parse host port default", FortiClient.parseHostPort("vpn.example.com")?.port == 443)
        check("forticlient parse host rejects flag", FortiClient.parseHostPort("-evil.example.com:443") == nil)
        let samplePubKey = "-----BEGIN PUBLIC KEY-----\nAAAA\n-----END PUBLIC KEY-----\n"
        check("forticlient spki pin deterministic", FortiClient.spkiPin(fromPublicKeyPEM: samplePubKey) == "pin-sha256:cJ6AyISHokEeHuTfufIqhhSS0gxHZRUMDHlKvXD4FHw=")
        check("forticlient extract cert hint", FortiClient.extractServerCertHint(from: "use --servercert pin-sha256:abc+/123=") == "pin-sha256:abc+/123=")
        check("posix quote escapes single quote", Engine.posixQuote("/a/b'c d") == "'/a/b'\\''c d'")
        let spacedArgs = Engine.openConnectArguments(
            host: "https://203.0.113.10:433",
            user: "alice",
            pidFile: "/Users/x/Application Support/p.pid",
            timeout: 30,
            vpnProtocol: "fortinet",
            serverCert: "pin-sha256:AAAA=",
            script: "'/Applications/My App.app/vpnc-script-netlink.sh' '/opt/homebrew/etc/vpnc/vpnc-script' '/Users/x/Application Support/a.log'"
        )
        check("script argument appended after host", spacedArgs.contains { $0.hasPrefix("--script=") })
        let spacedCmd = "/opt/homebrew/bin/openconnect " + spacedArgs.joined(separator: " ")
        check("host parsed despite spaced script", Engine.hostInOpenConnect(spacedCmd) == "203.0.113.10:433")
        check("shadowrocket app path", Engine.systemVPNAppPath(kind: "shadowrocket") == "/Applications/Shadowrocket.app")
        check("forticlient app path", Engine.systemVPNAppPath(kind: "forticlient") == "/Applications/FortiClient.app")
        if FileManager.default.fileExists(atPath: "/Applications/FortiClient.app") {
            check("forticlient icon file", AppIcon.bundledIconURL(appPath: "/Applications/FortiClient.app")?.lastPathComponent == "electron.icns")
            check("forticlient icon loads", AppIcon.image(forApp: "/Applications/FortiClient.app")?.isValid == true)
            }
        if FileManager.default.fileExists(atPath: "/Applications/Shadowrocket.app") {
            check("shadowrocket icon loads", AppIcon.image(forApp: "/Applications/Shadowrocket.app")?.isValid == true)
        }
        check("missing app has no icon", AppIcon.image(forApp: "/Applications/NetLinkMissing.app") == nil)
        check("shadowrocket bundle id", Engine.systemVPNBundleID(kind: "shadowrocket") == "com.liguangming.Shadowrocket")
        check("forticlient bundle id", Engine.systemVPNBundleID(kind: "forticlient") == "com.fortinet.FortiClient")
        check("forticlient also quits the tray", Engine.systemVPNBundleIDs(kind: "forticlient").contains("com.fortinet.forticlient.macos.vpn"))
        check("openconnect is not a system app", Engine.systemVPNAppPath(kind: "openconnect") == nil && Engine.systemVPNBundleID(kind: "openconnect") == nil)
        check(
            "shadowrocket extension is the app",
            Engine.isSystemVPNAppProcess(kind: "shadowrocket", command: "/private/var/folders/x/d/Wrapper/Shadowrocket.app/PlugIns/PacketTunnel.appex/PacketTunnel")
        )
        check(
            "fortitray is the app",
            Engine.isSystemVPNAppProcess(kind: "forticlient", command: "Contents/Resources/FortiTray/FortiTray.app/Contents/MacOS/FortiTray")
        )
        check(
            "forticlient daemon is not the app",
            !Engine.isSystemVPNAppProcess(kind: "forticlient", command: "/Library/Application Support/Fortinet/FortiClient/bin/fctctld")
        )
        check(
            "forticlient system extension is not the app",
            !Engine.isSystemVPNAppProcess(kind: "forticlient", command: "/Library/SystemExtensions/abc/com.fortinet.forticlient.macos.vpn.nwextension.systemextension/Contents/MacOS/com.fortinet.forticlient.macos.vpn.nwextension")
        )
        check("spawn dry service", spawnDry())
        if failed == 0 {
            print("self-test passed")
            return 0
        }
        print("self-test failed: \(failed)")
        return 1
    }

    private static func spawnDry() -> Bool {
        guard let executable = Bundle.main.executableURL else { return false }
        let logURL = FileManager.default.temporaryDirectory.appendingPathComponent("netlink-dry-\(getpid()).log")
        defer { try? FileManager.default.removeItem(at: logURL) }
        var environment = ProcessInfo.processInfo.environment
        environment["NETLINK_SERVICE_DRY"] = "1"
        guard let pid = try? Spawn.launch(
            executable: executable,
            arguments: ["--service"],
            logPath: logURL.path,
            environment: environment
        ), pid > 0 else { return false }
        defer { Darwin.kill(pid, SIGTERM) }

        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let text = try? String(contentsOf: logURL, encoding: .utf8), text.contains("dry-ready") {
                return Darwin.kill(pid, 0) == 0 || errno == EPERM
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return false
    }
}

enum StatusCLI {
    static func run() -> Int32 {
        let (vpn, tunnel) = Engine.probe(heal: false)
        print(tr("VPN: \(vpn.phase.title) pid=\(vpn.pid.map(String.init) ?? "-") 进程=\(vpn.processAlive ? "在" : "不在") 路由=\(vpn.routePresent ? "有" : "无") 网关=\(vpn.gatewayReachable ? "通" : "不通") \(vpn.watch.label)", "VPN: \(vpn.phase.title) pid=\(vpn.pid.map(String.init) ?? "-") process=\(vpn.processAlive ? "up" : "down") route=\(vpn.routePresent ? "yes" : "no") gateway=\(vpn.gatewayReachable ? "reachable" : "unreachable") \(vpn.watch.label)"))
        if vpn.credentialOK {
            print(tr("账号: \(vpn.user) @ \(vpn.host)", "Account: \(vpn.user) @ \(vpn.host)"))
        } else {
            print(tr("账号: 凭据不完整", "Account: credentials incomplete"))
        }
        print(tr("隧道: \(tunnel.okCount)/\(tunnel.ports.count) autossh=\(tunnel.autosshRunning ? "在" : "不在") \(tunnel.watch.label)", "Tunnel: \(tunnel.okCount)/\(tunnel.ports.count) autossh=\(tunnel.autosshRunning ? "running" : "not running") \(tunnel.watch.label)"))
        for port in tunnel.ports {
            let state = port.httpOK ? tr("通", "OK") : (port.listening ? tr("无响应", "no response") : tr("未听", "not listening"))
            print("  \(port.name) \(port.browseLabel) → \(port.target) \(state)")
        }
        fflush(stdout)
        return 0
    }
}
