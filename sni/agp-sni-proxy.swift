import Foundation
import Darwin

private let allowlist: Set<String> = [
    "www.googleapis.com",
    "oauth2.googleapis.com"
]
private let maxConcurrentConns = 64
private let connSemaphore = DispatchSemaphore(value: maxConcurrentConns)
private let resolverTTL: TimeInterval = 300.0

private enum UpstreamProto: String {
    case http
    case socks5
}

private struct Config {
    var proxyPort: UInt16 = 0
    var proxyProto: UpstreamProto = .http
    var bindV4: String = "127.88.43.1"
    var bindV6: String = "::1"
    var listenPort: UInt16 = 443
    var pidFile: String = ""
    var dropUID: uid_t?
    var dropGID: gid_t?
}

private struct DnsCacheEntry {
    var ips: [String]
    var expiresAt: Date
}

private final class PublicIPResolver {
    private let lock = NSLock()
    private var cache: [String: DnsCacheEntry] = [:]

    func resolve(host: String, proxyPort: UInt16, proto: UpstreamProto) -> [String] {
        guard allowlist.contains(host) else { return [] }
        let now = Date()
        lock.lock()
        if let entry = cache[host], entry.expiresAt > now, !entry.ips.isEmpty {
            let cached = entry.ips
            lock.unlock()
            return cached
        }
        lock.unlock()

        var resolved = resolveViaDoH(host: host, proxyPort: proxyPort, proto: proto)
        if resolved.isEmpty {
            resolved = resolveViaDnsOverTcp(host: host, proxyPort: proxyPort, proto: proto)
        }
        if !resolved.isEmpty {
            lock.lock()
            cache[host] = DnsCacheEntry(ips: resolved, expiresAt: Date().addingTimeInterval(resolverTTL))
            lock.unlock()
        }
        return resolved
    }

    func invalidate(host: String, badIP: String) {
        lock.lock()
        defer { lock.unlock() }
        guard var entry = cache[host] else { return }
        entry.ips.removeAll { $0 == badIP }
        if entry.ips.isEmpty {
            cache.removeValue(forKey: host)
        } else {
            cache[host] = entry
        }
    }
}

private let ipResolver = PublicIPResolver()

private func parsePublicIPv4Bytes(_ ip: String) -> [UInt8]? {
    var addr = in_addr()
    guard ip.withCString({ inet_pton(AF_INET, $0, &addr) }) == 1 else { return nil }
    let val = UInt32(bigEndian: addr.s_addr)
    let a = UInt8((val >> 24) & 0xFF)
    let b = UInt8((val >> 16) & 0xFF)
    let c = UInt8((val >> 8) & 0xFF)
    let d = UInt8(val & 0xFF)

    if a == 0 { return nil }                              // 0.0.0.0/8
    if a == 10 { return nil }                             // 10.0.0.0/8
    if a == 100 && (b >= 64 && b <= 127) { return nil }   // 100.64.0.0/10
    if a == 127 { return nil }                            // 127.0.0.0/8
    if a == 169 && b == 254 { return nil }                // 169.254.0.0/16
    if a == 172 && (b >= 16 && b <= 31) { return nil }    // 172.16.0.0/12
    if a == 192 && b == 0 && (c == 0 || c == 2) { return nil }
    if a == 192 && b == 168 { return nil }                // 192.168.0.0/16
    if a == 198 && (b == 18 || b == 19) { return nil }    // 198.18.0.0/15 (FakeIP)
    if a == 198 && b == 51 && c == 100 { return nil }
    if a == 203 && b == 0 && c == 113 { return nil }
    if a >= 224 { return nil }                            // Multicast / reserved
    return [a, b, c, d]
}

private func resolveViaDoH(host: String, proxyPort: UInt16, proto: UpstreamProto) -> [String] {
    let urls = [
        "https://1.1.1.1/dns-query?name=\(host)&type=A",
        "https://8.8.8.8/resolve?name=\(host)&type=A"
    ]
    let conf = URLSessionConfiguration.ephemeral
    conf.urlCache = nil
    conf.httpCookieStorage = nil
    conf.requestCachePolicy = .reloadIgnoringLocalCacheData
    conf.timeoutIntervalForRequest = 3.5
    conf.timeoutIntervalForResource = 4.0
    switch proto {
    case .http:
        conf.connectionProxyDictionary = [
            "HTTPEnable": 1,
            "HTTPProxy": "127.0.0.1",
            "HTTPPort": Int(proxyPort),
            "HTTPSEnable": 1,
            "HTTPSProxy": "127.0.0.1",
            "HTTPSPort": Int(proxyPort)
        ]
    case .socks5:
        conf.connectionProxyDictionary = [
            "SOCKSEnable": 1,
            "SOCKSProxy": "127.0.0.1",
            "SOCKSPort": Int(proxyPort)
        ]
    }
    let session = URLSession(configuration: conf)
    defer { session.invalidateAndCancel() }

    for rawURL in urls {
        guard let url = URL(string: rawURL) else { continue }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3.5)
        req.setValue("application/dns-json", forHTTPHeaderField: "Accept")
        let sem = DispatchSemaphore(value: 0)
        var resultIPs: [String] = []
        let task = session.dataTask(with: req) { data, response, _ in
            defer { sem.signal() }
            guard let httpResp = response as? HTTPURLResponse,
                  httpResp.statusCode == 200,
                  let data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let answers = obj["Answer"] as? [[String: Any]] else {
                return
            }
            for ans in answers {
                let typeVal = ans["type"] as? Int ?? 0
                if typeVal == 1, let ipStr = ans["data"] as? String, parsePublicIPv4Bytes(ipStr) != nil {
                    if !resultIPs.contains(ipStr) {
                        resultIPs.append(ipStr)
                    }
                }
            }
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 4.0)
        if !resultIPs.isEmpty {
            return resultIPs
        }
    }
    return []
}

private func buildDnsQueryA(host: String) -> [UInt8]? {
    var body = [UInt8]()
    let txid = UInt16.random(in: 1...UInt16.max)
    body.append(UInt8((txid >> 8) & 0xFF))
    body.append(UInt8(txid & 0xFF))
    body.append(contentsOf: [0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
    for label in host.split(separator: ".") {
        let bytes = Array(label.utf8)
        guard !bytes.isEmpty, bytes.count <= 63 else { return nil }
        body.append(UInt8(bytes.count))
        body.append(contentsOf: bytes)
    }
    body.append(0x00)
    body.append(contentsOf: [0x00, 0x01, 0x00, 0x01]) // QTYPE=A, QCLASS=IN
    var framed = [UInt8(body.count >> 8), UInt8(body.count & 0xFF)]
    framed.append(contentsOf: body)
    return framed
}

private func skipDnsName(_ msg: [UInt8], offset: Int) -> Int? {
    var p = offset
    var jumps = 0
    while p < msg.count {
        let b = msg[p]
        if b == 0 {
            return p + 1
        }
        if (b & 0xC0) == 0xC0 {
            guard p + 1 < msg.count else { return nil }
            return p + 2
        }
        let labelLen = Int(b)
        p += 1 + labelLen
        jumps += 1
        if jumps > 64 { return nil }
    }
    return nil
}

private func parseDnsReplyA(_ msg: [UInt8]) -> [String] {
    guard msg.count >= 12 else { return [] }
    let qdCount = (Int(msg[4]) << 8) | Int(msg[5])
    let anCount = (Int(msg[6]) << 8) | Int(msg[7])
    var p = 12
    for _ in 0..<qdCount {
        guard let next = skipDnsName(msg, offset: p), next + 4 <= msg.count else { return [] }
        p = next + 4
    }
    var ips: [String] = []
    for _ in 0..<anCount {
        guard let next = skipDnsName(msg, offset: p), next + 10 <= msg.count else { break }
        p = next
        let rtype = (Int(msg[p]) << 8) | Int(msg[p + 1])
        let rclass = (Int(msg[p + 2]) << 8) | Int(msg[p + 3])
        let rdlen = (Int(msg[p + 8]) << 8) | Int(msg[p + 9])
        p += 10
        guard p + rdlen <= msg.count else { break }
        if rtype == 1 && rclass == 1 && rdlen == 4 {
            let ipStr = "\(msg[p]).\(msg[p + 1]).\(msg[p + 2]).\(msg[p + 3])"
            if parsePublicIPv4Bytes(ipStr) != nil && !ips.contains(ipStr) {
                ips.append(ipStr)
            }
        }
        p += rdlen
    }
    return ips
}

private func resolveViaDnsOverTcp(host: String, proxyPort: UInt16, proto: UpstreamProto) -> [String] {
    guard let query = buildDnsQueryA(host: host) else { return [] }
    for dnsIP in ["8.8.8.8", "1.1.1.1"] {
        guard let fd = openUpstreamIP(proxyPort: proxyPort, proto: proto, targetIP: dnsIP, targetPort: 53) else {
            continue
        }
        defer { close(fd) }
        setSocketTimeouts(fd, seconds: 4)
        guard sendAll(fd, bytes: query),
              let lenBuf = recvExact(fd, count: 2) else {
            continue
        }
        let msgLen = (Int(lenBuf[0]) << 8) | Int(lenBuf[1])
        guard msgLen >= 12, msgLen <= 4096,
              let reply = recvExact(fd, count: msgLen) else {
            continue
        }
        let ips = parseDnsReplyA(reply)
        if !ips.isEmpty {
            return ips
        }
    }
    return []
}

private func parseArgs() -> Config? {
    var cfg = Config()
    let args = CommandLine.arguments
    var i = 1
    while i < args.count {
        let key = args[i]
        guard i + 1 < args.count else { return nil }
        let val = args[i + 1]
        switch key {
        case "--proxy-port":
            guard let p = UInt16(val), p >= 1024 else { return nil }
            cfg.proxyPort = p
        case "--proxy-proto":
            guard let proto = UpstreamProto(rawValue: val) else { return nil }
            cfg.proxyProto = proto
        case "--bind-v4":
            cfg.bindV4 = val
        case "--bind-v6":
            cfg.bindV6 = val
        case "--port":
            guard let p = UInt16(val), p >= 1 else { return nil }
            cfg.listenPort = p
        case "--pid-file":
            cfg.pidFile = val
        case "--drop-uid":
            guard let u = UInt32(val) else { return nil }
            cfg.dropUID = uid_t(u)
        case "--drop-gid":
            guard let g = UInt32(val) else { return nil }
            cfg.dropGID = gid_t(g)
        default:
            return nil
        }
        i += 2
    }
    guard cfg.proxyPort >= 1024 else { return nil }
    return cfg
}

private func setSocketTimeouts(_ fd: Int32, seconds: Int) {
    var tv = timeval(tv_sec: seconds, tv_usec: 0)
    withUnsafePointer(to: &tv) { ptr in
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
    }
}

private func createListenerV4(ip: String, port: UInt16) -> Int32? {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var yes: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
    setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    guard ip.withCString({ inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else {
        close(fd)
        return nil
    }
    let bindRes = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bindRes == 0, listen(fd, 128) == 0 else {
        close(fd)
        return nil
    }
    return fd
}

private func createListenerV6(ip: String, port: UInt16) -> Int32? {
    let fd = socket(AF_INET6, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var yes: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
    setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
    setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &yes, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr_in6()
    addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
    addr.sin6_family = sa_family_t(AF_INET6)
    addr.sin6_port = port.bigEndian
    guard ip.withCString({ inet_pton(AF_INET6, $0, &addr.sin6_addr) }) == 1 else {
        close(fd)
        return nil
    }
    let bindRes = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in6>.size))
        }
    }
    guard bindRes == 0, listen(fd, 128) == 0 else {
        close(fd)
        return nil
    }
    return fd
}

private func writePidFile(_ path: String) -> Bool {
    guard !path.isEmpty else { return true }
    let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o644)
    guard fd >= 0 else { return false }
    let pidText = "\(getpid())\n"
    let ok = pidText.withCString { cstr -> Bool in
        let len = strlen(cstr)
        return Darwin.write(fd, cstr, len) == len
    }
    close(fd)
    return ok
}

private func extractSNI(from data: [UInt8]) -> String? {
    guard data.count >= 5, data[0] == 0x16 else { return nil }
    let recLen = (Int(data[3]) << 8) | Int(data[4])
    guard data.count >= 5 + recLen else { return nil }
    let hsStart = 5
    let hsEnd = hsStart + recLen
    guard hsEnd - hsStart >= 4, data[hsStart] == 0x01 else { return nil }
    let hsLen = (Int(data[hsStart + 1]) << 16) | (Int(data[hsStart + 2]) << 8) | Int(data[hsStart + 3])
    guard hsStart + 4 + hsLen <= hsEnd else { return nil }

    var p = hsStart + 4 + 34
    guard p < hsEnd else { return nil }
    let sidLen = Int(data[p])
    p += 1 + sidLen
    guard p + 2 <= hsEnd else { return nil }
    let csLen = (Int(data[p]) << 8) | Int(data[p + 1])
    p += 2 + csLen
    guard p < hsEnd else { return nil }
    let compLen = Int(data[p])
    p += 1 + compLen
    guard p + 2 <= hsEnd else { return nil }
    let extTotal = (Int(data[p]) << 8) | Int(data[p + 1])
    p += 2
    let extEnd = min(hsEnd, p + extTotal)

    while p + 4 <= extEnd {
        let extType = (Int(data[p]) << 8) | Int(data[p + 1])
        let extLen = (Int(data[p + 2]) << 8) | Int(data[p + 3])
        p += 4
        if extType == 0x0000 {
            guard p + 2 <= extEnd else { return nil }
            let listLen = (Int(data[p]) << 8) | Int(data[p + 1])
            var q = p + 2
            let listEnd = min(extEnd, q + listLen)
            while q + 3 <= listEnd {
                let nameType = data[q]
                let nameLen = (Int(data[q + 1]) << 8) | Int(data[q + 2])
                q += 3
                if nameType == 0, q + nameLen <= listEnd {
                    let slice = data[q..<(q + nameLen)]
                    var host = String(bytes: slice, encoding: .ascii)?.lowercased() ?? ""
                    while host.hasSuffix(".") { host.removeLast() }
                    return host
                }
                q += nameLen
            }
            return nil
        }
        p += extLen
    }
    return nil
}

private func sendAll(_ fd: Int32, bytes: [UInt8]) -> Bool {
    return bytes.withUnsafeBytes { rawBuf -> Bool in
        guard let base = rawBuf.baseAddress else { return true }
        var sent = 0
        while sent < bytes.count {
            let n = Darwin.send(fd, base.advanced(by: sent), bytes.count - sent, 0)
            if n > 0 {
                sent += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }
}

private func recvExact(_ fd: Int32, count: Int) -> [UInt8]? {
    var out = [UInt8](repeating: 0, count: count)
    var got = 0
    while got < count {
        let n = out.withUnsafeMutableBytes { rawBuf in
            Darwin.recv(fd, rawBuf.baseAddress!.advanced(by: got), count - got, 0)
        }
        if n > 0 {
            got += n
        } else if n < 0 && errno == EINTR {
            continue
        } else {
            return nil
        }
    }
    return out
}

private func connectLocalProxy(port: UInt16, timeoutMs: Int32 = 10000) -> Int32? {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }

    let flags = fcntl(fd, F_GETFL, 0)
    _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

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
    if res != 0 && errno != EINPROGRESS {
        close(fd)
        return nil
    }
    if res != 0 {
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let pr = poll(&pfd, 1, timeoutMs)
        if pr <= 0 {
            close(fd)
            return nil
        }
        var soErr: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        if getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len) != 0 || soErr != 0 {
            close(fd)
            return nil
        }
    }

    _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
    setSocketTimeouts(fd, seconds: 10)
    return fd
}

// Always connect upstream using a validated public IPv4 address so proxy daemons
// with use-hosts: true never look up /etc/hosts and loop back into port 443.
private func openUpstreamIP(proxyPort: UInt16, proto: UpstreamProto, targetIP: String, targetPort: UInt16) -> Int32? {
    guard let ipBytes = parsePublicIPv4Bytes(targetIP) else { return nil }
    guard let up = connectLocalProxy(port: proxyPort) else { return nil }
    switch proto {
    case .http:
        let req = "CONNECT \(targetIP):\(targetPort) HTTP/1.1\r\nHost: \(targetIP):\(targetPort)\r\nProxy-Connection: keep-alive\r\n\r\n"
        guard sendAll(up, bytes: Array(req.utf8)) else {
            close(up)
            return nil
        }
        var hdr = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: 4096)
        var done = false
        while hdr.count < 8192 {
            let n = chunk.withUnsafeMutableBytes { buf in
                Darwin.recv(up, buf.baseAddress!, buf.count, 0)
            }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            hdr.append(contentsOf: chunk[0..<n])
            if let str = String(bytes: hdr, encoding: .isoLatin1), let range = str.range(of: "\r\n\r\n") {
                let head = String(str[..<range.lowerBound])
                let statusLine = head.split(separator: "\r\n", maxSplits: 1).first ?? ""
                if statusLine.contains(" 200 ") {
                    done = true
                }
                break
            }
        }
        if !done {
            close(up)
            return nil
        }
        return up

    case .socks5:
        guard sendAll(up, bytes: [0x05, 0x01, 0x00]),
              let methodResp = recvExact(up, count: 2),
              methodResp[0] == 0x05, methodResp[1] == 0x00 else {
            close(up)
            return nil
        }
        var req: [UInt8] = [0x05, 0x01, 0x00, 0x01]
        req.append(contentsOf: ipBytes)
        req.append(UInt8((targetPort >> 8) & 0xFF))
        req.append(UInt8(targetPort & 0xFF))
        guard sendAll(up, bytes: req),
              let head = recvExact(up, count: 4),
              head[0] == 0x05, head[1] == 0x00 else {
            close(up)
            return nil
        }
        let atyp = head[3]
        var addrLen = 0
        switch atyp {
        case 0x01: addrLen = 4
        case 0x04: addrLen = 16
        case 0x03:
            guard let l = recvExact(up, count: 1) else { close(up); return nil }
            addrLen = Int(l[0])
        default:
            close(up)
            return nil
        }
        guard recvExact(up, count: addrLen + 2) != nil else {
            close(up)
            return nil
        }
        return up
    }
}

private func relay(_ clientFd: Int32, _ upstreamFd: Int32) {
    setSocketTimeouts(clientFd, seconds: 0)
    setSocketTimeouts(upstreamFd, seconds: 0)
    var clientOpen = true
    var upstreamOpen = true
    var buf = [UInt8](repeating: 0, count: 65536)

    while clientOpen && upstreamOpen {
        var pfds = [
            pollfd(fd: clientFd, events: Int16(POLLIN), revents: 0),
            pollfd(fd: upstreamFd, events: Int16(POLLIN), revents: 0)
        ]
        let pr = poll(&pfds, 2, 120_000)
        if pr < 0 {
            if errno == EINTR { continue }
            break
        }
        if pr == 0 {
            break
        }
        if (pfds[0].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
            let n = buf.withUnsafeMutableBytes { ptr in
                Darwin.recv(clientFd, ptr.baseAddress!, ptr.count, 0)
            }
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                shutdown(upstreamFd, SHUT_WR)
                clientOpen = false
            } else {
                if !sendAll(upstreamFd, bytes: Array(buf[0..<n])) {
                    break
                }
            }
        }
        if (pfds[1].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
            let n = buf.withUnsafeMutableBytes { ptr in
                Darwin.recv(upstreamFd, ptr.baseAddress!, ptr.count, 0)
            }
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                shutdown(clientFd, SHUT_WR)
                upstreamOpen = false
            } else {
                if !sendAll(clientFd, bytes: Array(buf[0..<n])) {
                    break
                }
            }
        }
    }
}

private func handleClient(_ clientFd: Int32, config: Config) {
    var upstreamFd: Int32? = nil
    defer {
        close(clientFd)
        if let u = upstreamFd { close(u) }
        connSemaphore.signal()
    }
    setSocketTimeouts(clientFd, seconds: 5)
    var buf = [UInt8]()
    var tmp = [UInt8](repeating: 0, count: 4096)
    while buf.count < 16384 {
        let n = tmp.withUnsafeMutableBytes { ptr in
            Darwin.recv(clientFd, ptr.baseAddress!, ptr.count, 0)
        }
        if n < 0 && errno == EINTR { continue }
        if n <= 0 { break }
        buf.append(contentsOf: tmp[0..<n])
        if extractSNI(from: buf) != nil { break }
        if buf.count >= 5 && buf[0] == 0x16 {
            let need = 5 + ((Int(buf[3]) << 8) | Int(buf[4]))
            if buf.count >= need { break }
        }
    }
    guard !buf.isEmpty, let sni = extractSNI(from: buf), allowlist.contains(sni) else {
        return
    }
    let ips = ipResolver.resolve(host: sni, proxyPort: config.proxyPort, proto: config.proxyProto)
    guard !ips.isEmpty else {
        return
    }
    var connectedUp: Int32? = nil
    for ip in ips.prefix(3) {
        if let up = openUpstreamIP(proxyPort: config.proxyPort, proto: config.proxyProto, targetIP: ip, targetPort: 443) {
            connectedUp = up
            break
        } else {
            ipResolver.invalidate(host: sni, badIP: ip)
        }
    }
    guard let up = connectedUp else {
        return
    }
    upstreamFd = up
    guard sendAll(up, bytes: buf) else {
        return
    }
    relay(clientFd, up)
}

private func acceptLoop(_ serverFd: Int32, config: Config) {
    while true {
        var sa = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let clientFd = withUnsafeMutablePointer(to: &sa) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.accept(serverFd, saPtr, &len)
            }
        }
        if clientFd < 0 {
            if errno == EINTR { continue }
            break
        }
        if connSemaphore.wait(timeout: .now()) == .timedOut {
            close(clientFd)
            continue
        }
        DispatchQueue.global(qos: .userInitiated).async {
            handleClient(clientFd, config: config)
        }
    }
}

guard let cfg = parseArgs() else {
    fputs("Usage: agp-sni-proxy --proxy-port <port> --proxy-proto <http|socks5> [--bind-v4 <ip>] [--bind-v6 <ip>] [--port <port>] [--pid-file <path>] [--drop-uid <uid>] [--drop-gid <gid>]\n", stderr)
    exit(2)
}

signal(SIGPIPE, SIG_IGN)
signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)

let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
termSource.setEventHandler { Darwin._exit(0) }
termSource.resume()

let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
intSource.setEventHandler { Darwin._exit(0) }
intSource.resume()

var listeners: [Int32] = []
if !cfg.bindV4.isEmpty {
    guard let fd4 = createListenerV4(ip: cfg.bindV4, port: cfg.listenPort) else {
        fputs("Failed to bind IPv4 \(cfg.bindV4):\(cfg.listenPort) (errno=\(errno))\n", stderr)
        exit(1)
    }
    listeners.append(fd4)
}
if !cfg.bindV6.isEmpty {
    guard let fd6 = createListenerV6(ip: cfg.bindV6, port: cfg.listenPort) else {
        for fd in listeners { close(fd) }
        fputs("Failed to bind IPv6 [\(cfg.bindV6)]:\(cfg.listenPort) (errno=\(errno))\n", stderr)
        exit(1)
    }
    listeners.append(fd6)
}
guard !listeners.isEmpty else {
    fputs("No listen addresses configured\n", stderr)
    exit(2)
}

if !writePidFile(cfg.pidFile) {
    fputs("Failed to write pid file\n", stderr)
    exit(1)
}

if let gid = cfg.dropGID {
    if setgid(gid) != 0 {
        fputs("Failed to drop gid (errno=\(errno))\n", stderr)
        exit(1)
    }
}
if let uid = cfg.dropUID {
    if setuid(uid) != 0 {
        fputs("Failed to drop uid (errno=\(errno))\n", stderr)
        exit(1)
    }
}
if (cfg.dropUID != nil || cfg.dropGID != nil) && geteuid() == 0 {
    fputs("Refusing to continue as root after drop request\n", stderr)
    exit(1)
}

for fd in listeners {
    DispatchQueue.global(qos: .userInitiated).async {
        acceptLoop(fd, config: cfg)
    }
}

dispatchMain()
