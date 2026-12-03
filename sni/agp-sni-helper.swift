import Foundation
import Darwin

private let baseDir = "/usr/local/lib/agp"
private let runDir = "/usr/local/lib/agp/run"
private let helperBin = "/usr/local/lib/agp/agp-sni-helper"
private let proxyBin = "/usr/local/lib/agp/agp-sni-proxy"
private let pidFile = "/usr/local/lib/agp/run/sni-proxy.pid"
private let configPathFile = "/usr/local/lib/agp/config_path.txt"
private let sudoersFile = "/etc/sudoers.d/agp-gemini-sni"
private let hostsFile = "/etc/hosts"
private let aliasIP = "127.88.43.1"
private let listenPort: UInt16 = 443
private let dropUID: uid_t = 65534 // nobody
private let dropGID: gid_t = 65534 // nobody
private let markBegin = "# >>> antigravity-proxy (gemini-oauth-443) >>>"
private let markEnd = "# <<< antigravity-proxy (gemini-oauth-443) <<<"
private let allowDomains = ["www.googleapis.com", "oauth2.googleapis.com"]

@_silgen_name("proc_pidpath")
private func darwin_proc_pidpath(_ pid: Int32, _ buffer: UnsafeMutablePointer<CChar>, _ buffersize: UInt32) -> Int32

private func fail(_ msg: String, code: Int32 = 1) -> Never {
    fputs("agp-sni-helper: \(msg)\n", stderr)
    exit(code)
}

private func runTool(_ path: String, _ args: [String], ignoreStatus: Bool = false) -> (status: Int32, output: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do {
        try p.run()
    } catch {
        return (-1, error.localizedDescription)
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    let out = String(data: data, encoding: .utf8) ?? ""
    if !ignoreStatus && p.terminationStatus != 0 {
        return (p.terminationStatus, out)
    }
    return (p.terminationStatus, out)
}

private func verifyRootOwnedReadOnly(_ path: String, mustBeExecutable: Bool = false) -> Bool {
    var st = stat()
    guard lstat(path, &st) == 0 else { return false }
    let fileType = st.st_mode & S_IFMT
    if fileType == S_IFLNK { return false }
    if mustBeExecutable && fileType != S_IFREG { return false }
    if st.st_uid != 0 { return false }
    if (st.st_mode & 0o022) != 0 { return false }
    if mustBeExecutable && (st.st_mode & 0o100) == 0 { return false }
    return true
}

private func tcpConnectProbeV4(_ ip: String, port: UInt16, timeoutMs: Int32 = 350) -> Bool {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    let flags = fcntl(fd, F_GETFL, 0)
    _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    guard ip.withCString({ inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else { return false }

    let res = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    if res == 0 { return true }
    if errno != EINPROGRESS { return false }
    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
    guard poll(&pfd, 1, timeoutMs) > 0 else { return false }
    var soErr: Int32 = 0
    var len = socklen_t(MemoryLayout<Int32>.size)
    return getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len) == 0 && soErr == 0
}

private func tcpConnectProbeV6(_ ip: String, port: UInt16, timeoutMs: Int32 = 350) -> Bool {
    let fd = socket(AF_INET6, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    let flags = fcntl(fd, F_GETFL, 0)
    _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

    var addr = sockaddr_in6()
    addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
    addr.sin6_family = sa_family_t(AF_INET6)
    addr.sin6_port = port.bigEndian
    guard ip.withCString({ inet_pton(AF_INET6, $0, &addr.sin6_addr) }) == 1 else { return false }

    let res = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in6>.size))
        }
    }
    if res == 0 { return true }
    if errno != EINPROGRESS { return false }
    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
    guard poll(&pfd, 1, timeoutMs) > 0 else { return false }
    var soErr: Int32 = 0
    var len = socklen_t(MemoryLayout<Int32>.size)
    return getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len) == 0 && soErr == 0
}

private func probeHttpProxy(port: UInt16) -> Bool {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    var tv = timeval(tv_sec: 3, tv_usec: 0)
    withUnsafePointer(to: &tv) { ptr in
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
    }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    _ = "127.0.0.1".withCString { inet_pton(AF_INET, $0, &addr.sin_addr) }
    let res = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard res == 0 else { return false }
    let probe = "HEAD http://www.gstatic.com/generate_204 HTTP/1.1\r\nHost: www.gstatic.com\r\nConnection: close\r\n\r\n"
    let sent = probe.withCString { cstr in
        Darwin.send(fd, cstr, strlen(cstr), 0)
    }
    guard sent > 0 else { return false }
    var buf = [UInt8](repeating: 0, count: 16)
    let n = buf.withUnsafeMutableBytes { ptr in
        Darwin.recv(fd, ptr.baseAddress!, ptr.count, 0)
    }
    guard n >= 5 else { return false }
    return String(bytes: buf[0..<5], encoding: .ascii) == "HTTP/"
}

private func probeSocks5Proxy(port: UInt16) -> Bool {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    var tv = timeval(tv_sec: 1, tv_usec: 0)
    withUnsafePointer(to: &tv) { ptr in
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
    }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    _ = "127.0.0.1".withCString { inet_pton(AF_INET, $0, &addr.sin_addr) }
    let res = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard res == 0 else { return false }
    let hello: [UInt8] = [0x05, 0x02, 0x00, 0x02]
    let sent = hello.withUnsafeBytes { ptr in Darwin.send(fd, ptr.baseAddress!, 4, 0) }
    guard sent == 4 else { return false }
    var buf = [UInt8](repeating: 0, count: 2)
    let n = buf.withUnsafeMutableBytes { ptr in Darwin.recv(fd, ptr.baseAddress!, 2, 0) }
    return n == 2 && buf[0] == 0x05 && (buf[1] == 0x00 || buf[1] == 0x02)
}

private func readProxySettingsFromConfig() -> (port: UInt16, type: String)? {
    guard let cfgPathRaw = try? String(contentsOfFile: configPathFile, encoding: .utf8) else { return nil }
    let cfgPath = cfgPathRaw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cfgPath.isEmpty,
          let data = FileManager.default.contents(atPath: cfgPath),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let proxy = obj["proxy"] as? [String: Any] else {
        return nil
    }
    let host = (proxy["host"] as? String ?? "127.0.0.1").trimmingCharacters(in: .whitespacesAndNewlines)
    guard host == "127.0.0.1" || host == "localhost" else {
        return nil
    }
    let portInt = proxy["port"] as? Int ?? 0
    guard (1024...65535).contains(portInt) else { return nil }
    let ptype = (proxy["type"] as? String ?? "auto").lowercased()
    guard ["auto", "http", "socks5", "mixed"].contains(ptype) else { return nil }
    return (UInt16(portInt), ptype)
}

private func hostsHasMarkerBlock() -> Bool {
    guard let text = try? String(contentsOfFile: hostsFile, encoding: .utf8) else { return false }
    return text.components(separatedBy: .newlines).contains { $0.trimmingCharacters(in: .whitespaces) == markBegin }
}

private func stripHostsMarkerBlock(_ text: String) -> String {
    let lines = text.components(separatedBy: "\n")
    var out: [String] = []
    var inside = false
    for line in lines {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == markBegin {
            inside = true
            continue
        }
        if trimmed == markEnd {
            inside = false
            continue
        }
        if !inside {
            out.append(line)
        }
    }
    var joined = out.joined(separator: "\n")
    while joined.hasSuffix("\n\n") {
        joined.removeLast()
    }
    if !joined.isEmpty && !joined.hasSuffix("\n") {
        joined.append("\n")
    }
    return joined
}

private func writeHostsAtomically(_ content: String) throws {
    let tmpPath = "/etc/.hosts.agp.tmp.\(getpid())"
    let fd = open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
    guard fd >= 0 else {
        throw NSError(domain: POSIXError.errorDomain, code: Int(errno))
    }
    var ok = true
    let bytes = Array(content.utf8)
    bytes.withUnsafeBytes { rawBuf in
        if let base = rawBuf.baseAddress {
            var written = 0
            while written < bytes.count {
                let n = Darwin.write(fd, base.advanced(by: written), bytes.count - written)
                if n > 0 {
                    written += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    ok = false
                    break
                }
            }
        }
    }
    fchmod(fd, 0o644)
    fchown(fd, 0, 0)
    close(fd)
    guard ok else {
        unlink(tmpPath)
        throw NSError(domain: POSIXError.errorDomain, code: Int(EIO))
    }
    if rename(tmpPath, hostsFile) != 0 {
        let err = errno
        unlink(tmpPath)
        throw NSError(domain: POSIXError.errorDomain, code: Int(err))
    }
}

private func flushDNS() {
    _ = runTool("/usr/bin/dscacheutil", ["-flushcache"], ignoreStatus: true)
    _ = runTool("/usr/bin/killall", ["-HUP", "mDNSResponder"], ignoreStatus: true)
}

private func processPath(forPid pid: Int32) -> String? {
    var buf = [CChar](repeating: 0, count: 4096)
    let len = darwin_proc_pidpath(pid, &buf, UInt32(buf.count))
    guard len > 0 else { return nil }
    return String(cString: buf)
}

private func stopRunningProxy() {
    if let raw = try? String(contentsOfFile: pidFile, encoding: .utf8),
       let pid = Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
       pid > 1 {
        if let p = processPath(forPid: pid), p == proxyBin {
            _ = kill(pid, SIGTERM)
            let deadline = Date().addingTimeInterval(1.5)
            while Date() < deadline {
                if kill(pid, 0) != 0 { break }
                usleep(50_000)
            }
            if kill(pid, 0) == 0 {
                _ = kill(pid, SIGKILL)
                usleep(50_000)
            }
        }
    }
    unlink(pidFile)
}

private func lo0HasAlias() -> Bool {
    let res = runTool("/sbin/ifconfig", ["lo0"], ignoreStatus: true)
    return res.output.contains("inet \(aliasIP) ")
}

private func removeAliasIfPresent() {
    if lo0HasAlias() {
        _ = runTool("/sbin/ifconfig", ["lo0", "-alias", aliasIP], ignoreStatus: true)
    }
}

private func removeHostsBlockAndFlush() {
    if let text = try? String(contentsOfFile: hostsFile, encoding: .utf8),
       hostsHasMarkerBlock() {
        let cleaned = stripHostsMarkerBlock(text)
        try? writeHostsAtomically(cleaned)
        flushDNS()
    }
}

private func cmdDisable() {
    guard geteuid() == 0 else { fail("disable 必须以 root 身份运行") }
    removeHostsBlockAndFlush()
    stopRunningProxy()
    removeAliasIfPresent()
    print("Gemini 443 通道已关闭，/etc/hosts 与回环地址已还原。")
}

private func cmdEnable() {
    guard geteuid() == 0 else { fail("enable 必须以 root 身份运行") }
    guard verifyRootOwnedReadOnly(baseDir, mustBeExecutable: false),
          verifyRootOwnedReadOnly(proxyBin, mustBeExecutable: true) else {
        fail("安全校验失败: /usr/local/lib/agp 或 agp-sni-proxy 权限异常，请重新授权安装。")
    }

    var st = stat()
    if lstat(runDir, &st) != 0 {
        if mkdir(runDir, 0o700) != 0 {
            fail("无法创建运行目录: \(runDir)")
        }
        chown(runDir, 0, 0)
        chmod(runDir, 0o700)
    } else {
        guard (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == 0 else {
            fail("安全校验失败: \(runDir) 属主或类型异常")
        }
        chmod(runDir, 0o700)
    }

    guard let settings = readProxySettingsFromConfig() else {
        fail("配置文件无效：proxy.host 必须为 127.0.0.1/localhost，且 proxy.port 必须在 1024–65535 之间")
    }
    guard tcpConnectProbeV4("127.0.0.1", port: settings.port, timeoutMs: 1200) else {
        fail("本地代理 127.0.0.1:\(settings.port) 不可达，请先启动代理软件")
    }

    var upstreamProto = settings.type
    if upstreamProto == "auto" || upstreamProto == "mixed" {
        if probeHttpProxy(port: settings.port) {
            upstreamProto = "http"
        } else if probeSocks5Proxy(port: settings.port) {
            upstreamProto = "socks5"
        } else {
            fail("127.0.0.1:\(settings.port) 既非 HTTP 也非 SOCKS5 代理，无法建立 443 转发")
        }
    }

    // Fail-safe reset before re-binding cleanly with latest settings
    removeHostsBlockAndFlush()
    stopRunningProxy()
    if !lo0HasAlias() {
        let aliasRes = runTool("/sbin/ifconfig", ["lo0", "alias", aliasIP, "255.255.255.255", "up"], ignoreStatus: true)
        if aliasRes.status != 0 {
            fail("挂载回环别名 \(aliasIP) 失败: \(aliasRes.output)")
        }
    }

    if tcpConnectProbeV4(aliasIP, port: listenPort, timeoutMs: 250) || tcpConnectProbeV6("::1", port: listenPort, timeoutMs: 250) {
        removeAliasIfPresent()
        fail("本机 443 端口已被其他程序占用，无法开启 Gemini OAuth 443 通道")
    }

    // Spawn agp-sni-proxy detached from our stdio pipes so osascript/Process never hangs
    let args = [
        proxyBin,
        "--proxy-port", String(settings.port),
        "--proxy-proto", upstreamProto,
        "--bind-v4", aliasIP,
        "--bind-v6", "::1",
        "--port", String(listenPort),
        "--pid-file", pidFile,
        "--drop-uid", String(dropUID),
        "--drop-gid", String(dropGID)
    ]

    var pid: pid_t = 0
    var fileActions: posix_spawn_file_actions_t? = nil
    posix_spawn_file_actions_init(&fileActions)
    posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
    posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)

    var attr: posix_spawnattr_t? = nil
    posix_spawnattr_init(&attr)
    posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID))

    let cArgs = args.map { strdup($0) } + [nil]
    let spawnRc = cArgs.withUnsafeBufferPointer { ptr -> Int32 in
        var envp: [UnsafeMutablePointer<CChar>?] = [nil]
        return posix_spawn(&pid, proxyBin, &fileActions, &attr, ptr.baseAddress, &envp)
    }
    for p in cArgs where p != nil { free(p) }
    posix_spawn_file_actions_destroy(&fileActions)
    posix_spawnattr_destroy(&attr)

    if spawnRc != 0 {
        removeAliasIfPresent()
        fail("启动 agp-sni-proxy 失败 (rc=\(spawnRc))")
    }

    let deadline = Date().addingTimeInterval(3.0)
    var ready = false
    while Date() < deadline {
        if tcpConnectProbeV4(aliasIP, port: listenPort, timeoutMs: 200) && tcpConnectProbeV6("::1", port: listenPort, timeoutMs: 200) {
            ready = true
            break
        }
        if kill(pid, 0) != 0 { break }
        usleep(80_000)
    }
    guard ready else {
        stopRunningProxy()
        removeAliasIfPresent()
        fail("agp-sni-proxy 启动超时或 443 监听未就绪，已自动回滚")
    }

    do {
        let orig = try String(contentsOfFile: hostsFile, encoding: .utf8)
        var cleaned = stripHostsMarkerBlock(orig)
        var block = "\(markBegin)\n"
        for d in allowDomains {
            block += "\(aliasIP) \(d)\n"
            block += "::1 \(d)\n"
        }
        block += "\(markEnd)\n"
        cleaned += block
        try writeHostsAtomically(cleaned)
    } catch {
        stopRunningProxy()
        removeAliasIfPresent()
        fail("写入 /etc/hosts 失败，已自动回滚: \(error.localizedDescription)")
    }

    flushDNS()
    print("Gemini 443 通道已开启（\(allowDomains.joined(separator: ", ")) → 127.0.0.1:\(settings.port) [\(upstreamProto)]）")
}

private func cmdStatus() {
    let installed = verifyRootOwnedReadOnly(baseDir, mustBeExecutable: false) &&
        verifyRootOwnedReadOnly(helperBin, mustBeExecutable: true) &&
        verifyRootOwnedReadOnly(proxyBin, mustBeExecutable: true)
    let authorized = installed && FileManager.default.fileExists(atPath: sudoersFile)
    let hostsPresent = hostsHasMarkerBlock()
    let listeningV4 = tcpConnectProbeV4(aliasIP, port: listenPort, timeoutMs: 250)
    let listeningV6 = tcpConnectProbeV6("::1", port: listenPort, timeoutMs: 250)
    let proxyListening = listeningV4 && listeningV6
    let orphaned = hostsPresent && !proxyListening
    let enabled = hostsPresent && proxyListening
    let portVal = Int(readProxySettingsFromConfig()?.port ?? 0)

    let dict: [String: Any] = [
        "installed": installed,
        "authorized": authorized,
        "enabled": enabled,
        "hosts_present": hostsPresent,
        "proxy_listening": proxyListening,
        "orphaned_hosts": orphaned,
        "proxy_port": portVal,
        "alias_ip": aliasIP
    ]
    if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
       let str = String(data: data, encoding: .utf8) {
        print(str)
    } else {
        print("{}")
    }
}

private func cmdUninstall() {
    guard geteuid() == 0 else { fail("uninstall 必须以 root 身份运行") }
    cmdDisable()
    unlink(sudoersFile)
    try? FileManager.default.removeItem(atPath: baseDir)
    print("已撤销 443 授权并彻底清理 \(baseDir)")
}

let args = CommandLine.arguments
guard args.count == 2 else {
    fail("用法: agp-sni-helper <enable|disable|status|uninstall>", code: 2)
}

switch args[1] {
case "enable":
    cmdEnable()
case "disable":
    cmdDisable()
case "status":
    cmdStatus()
case "uninstall":
    cmdUninstall()
default:
    fail("不支持的动作: \(args[1])", code: 2)
}
